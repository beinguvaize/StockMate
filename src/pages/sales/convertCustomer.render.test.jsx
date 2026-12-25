import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * "Issue GST invoice" for a customer not in the list: the page adds them, then
 * asks for the invoice. A refused invoice must not leave them behind. The real
 * page and list, on a played clients table.
 */
const shop = vi.hoisted(() => ({ clients: new Map(), answers: [], asked: [], notes: [], sheet: null, pick: null, refuseDelete: null }));
const clientsTable = vi.hoisted(() => () => {
  const q = { where: {} };
  Object.assign(q, {
    insert: (row) => { q.row = row; return q; },
    update: (patch) => { q.patch = patch; return q; },
    eq: (k, v) => { q.where[k] = v; return q; },
    select: () => q,
    maybeSingle: async () => {
      if (q.row) { shop.clients.set(q.row.id, { ...q.row }); return { data: { id: q.row.id }, error: null, status: 201 }; }
      if (shop.refuseDelete) return { data: null, error: { ...shop.refuseDelete }, status: 400 };
      const c = shop.clients.get(q.where.id);
      if (!c || c.tenant_id !== q.where.tenant_id) return { data: null, error: null, status: 200 };
      Object.assign(c, q.patch);
      return { data: { id: c.id }, error: null, status: 200 };
    },
  });
  return q;
});
const any = vi.hoisted(() => new Proxy({}, { get: (_t, k) => (/loading/i.test(String(k)) ? false : /^(is|has|can)/.test(String(k)) ? () => false : []) }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: clientsTable, rpc: async () => ({ data: [], error: null }) }, restRpc: async () => ({ data: null, error: null }), restInsert: async () => ({}), restUpdate: async () => ({}) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' }, isOwner: true }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', currentTenant: {}, businessProfile: {}, businessType: 'RETAIL', isModuleOn: () => false }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => shop.notes.push(m) }) }));
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({
    sales: [], clients: [], invoices: [], salesReturns: [], loading: false, refetch: () => {},
    convertSaleToInvoice: async (id, opts) => { shop.asked.push(opts.client_id); return shop.answers.shift(); },
  }),
}));
for (const h of ['useInventory', 'usePeople', 'useTables', 'useKOT', 'useEstimates', 'useOrders']) vi.doMock(`../../hooks/${h}`, () => ({ [h]: () => any }));
const none = () => null;
for (const c of ['InvoiceBuilder', 'SalePrintDispatcher', 'SalesReturnForm', 'SalesReturnsList', 'TablesFloor']) vi.doMock(`./components/${c}`, () => ({ default: none }));
vi.mock('./components/InvoiceList', () => ({ default: (p) => { shop.pick = p.onConvertToInvoice; return null; } }));
vi.mock('./components/ConvertToInvoiceSheet', () => ({ default: (p) => { shop.sheet = p.onSubmit; return null; } }));
vi.mock('../../components/ui/Dialog', () => ({ default: (p) => (p.open ? p.children : null) }));
vi.mock('../../components/TopBarSlot', () => ({ default: none }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: none }));
vi.mock('../../components/sales/HeldDeliveryBanner', () => ({ default: none }));
globalThis.React = React;

const FORM = { client_id: null, name: 'New Buyer', gstin: '32ABCDE1234F1Z5', address: '', phone: '', place_of_supply: 'Kerala', due_days: 30, notes: '' };
const VOIDED = { error: { code: '22023', hint: 'BILL_IS_VOIDED', message: 'This bill was voided, so a GST invoice cannot be made for it.', status: 400 } };
const NO_ANSWER = { error: new TypeError('Failed to fetch') };
const MADE = { success: true, id: 'i', invoice_number: 'INV/2026-27/0001' };
const listed = () => [...shop.clients.values()].filter((c) => !c.deleted_at);

let dom, root, act;
const submit = async (form = FORM) => { let said = null; await act(async () => { try { await shop.sheet(form); } catch (e) { said = e.message; } }); return said; };
beforeEach(async () => {
  Object.assign(shop, { clients: new Map(), answers: [], asked: [], notes: [], sheet: null, pick: null, refuseDelete: null });
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: SalesPage } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[{ pathname: '/sales', state: { openSaleId: 'SAL-1' } }]}><SalesPage /></MemoryRouter>); });
  await act(async () => { shop.pick({ id: 'SAL-1', totalAmount: 100 }); });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('Issue GST invoice for a new customer', () => {
  it('made: the customer stays and is on the invoice', async () => {
    shop.answers = [MADE];
    expect(await submit()).toBe(null);
    expect(listed().map((c) => c.id)).toEqual(shop.asked);
    expect(listed()).toHaveLength(1);
  });
  it('refused: the sentence is shown and the customer is not left behind', async () => {
    shop.answers = [VOIDED];
    expect(await submit()).toBe(VOIDED.error.message);
    expect(shop.asked[0]).toMatch(/^CLI/);
    expect(listed()).toEqual([]);
  });
  it('no answer: it may have been made, so the customer stays, and the next try uses them again', async () => {
    shop.answers = [NO_ANSWER, { ...MADE, already_existed: true }];
    expect(await submit()).toMatch(/Failed to fetch/);
    expect(listed()).toHaveLength(1);
    expect(await submit()).toBe(null);
    expect(shop.asked[1]).toBe(shop.asked[0]);
    expect(listed()).toHaveLength(1);
  });
  it('the bill had its invoice already: the customer was not used, so not left behind', async () => {
    shop.answers = [{ ...MADE, already_existed: true }];
    expect(await submit()).toBe(null);
    expect(listed()).toEqual([]);
  });
  it('a customer picked from the list is never taken out', async () => {
    shop.clients.set('C1', { id: 'C1', tenant_id: 'T1' });
    shop.answers = [VOIDED];
    await submit({ ...FORM, client_id: 'C1' });
    expect(shop.asked).toEqual(['C1']);
    expect(listed()).toHaveLength(1);
  });
  it('cannot be taken out: it says so, with the refusal still shown', async () => {
    shop.answers = [VOIDED];
    shop.refuseDelete = { code: '42501', message: 'not allowed' };
    expect(await submit()).toBe(VOIDED.error.message);
    expect(shop.notes.join()).toMatch(/New Buyer was added to your customers, but not used/);
  });
});

describe('the bill list', () => {
  const offered = async (over) => {
    const { default: InvoiceList } = await vi.importActual('./components/InvoiceList.jsx');
    const el = dom.container.ownerDocument.createElement('div');
    const { createRoot } = await import('react-dom/client');
    const r = createRoot(el);
    const sale = { id: 'SAL-1', date: '2026-12-23', totalAmount: 100, paymentStatus: 'PAID', status: 'COMPLETED', items: [], ...over };
    await act(async () => { r.render(<MemoryRouter><InvoiceList sales={[sale]} clients={[]} initialDetailId="SAL-1" onConvertToInvoice={none} /></MemoryRouter>); });
    const t = document.body.textContent; // the bill's panel is drawn there
    await act(async () => r.unmount());
    return { offer: t.includes('Issue GST invoice'), issued: t.includes('GST invoice issued') };
  };
  it('offers a GST invoice on a standing or a refunded bill, not on a voided one', async () => {
    expect(await offered({})).toMatchObject({ offer: true });
    expect(await offered({ status: 'REFUNDED' })).toMatchObject({ offer: true });
    expect(await offered({ voided_at: '2026-12-23T07:00:00Z' })).toMatchObject({ offer: false, issued: false });
    expect(await offered({ status: 'VOIDED' })).toMatchObject({ offer: false });
    expect(await offered({ paymentStatus: 'VOIDED' })).toMatchObject({ offer: false });
  });
  it('a voided bill that has one still says so', async () => {
    expect(await offered({ status: 'VOIDED', invoice_id: 'i' })).toMatchObject({ offer: false, issued: true });
  });
});
