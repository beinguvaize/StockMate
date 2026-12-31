import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * "Issue GST invoice" for a customer not in the list. The server adds them with
 * the invoice (20270284); one without it needs them added first. Either way one
 * bill never adds two, and nobody is taken out again by the page. The real page
 * and list, on a played server.
 */
const shop = vi.hoisted(() => ({ clients: new Map(), oldServer: false, bill: '', invoice: null, lose: [], loseAdd: 0, addArrives: true, readFails: false, readWaits: null, refuseAdd: null, asked: [], notes: [], sheet: null, pick: null }));
const clientsTable = vi.hoisted(() => () => {
  const q = { where: {} };
  const run = async () => {
    // as lib/requestShare.js: a read joins the same one still running, unless it brings its own signal
    if (!q.row && shop.readWaits) {
      if (!q.signal && shop.running) return shop.running;
      const mine = shop.readWaits.then(() => ({ data: shop.clients.get(q.where.id) || null, error: null, status: 200 }));
      if (!q.signal) shop.running = mine;
      return mine;
    }
    if (!q.row && shop.readFails) return { data: null, error: new TypeError('Failed to fetch') };
    if (!q.row) return { data: shop.clients.get(q.where.id) || null, error: null, status: 200 };
    if (shop.refuseAdd) return { data: null, error: { ...shop.refuseAdd }, status: 403 };
    if (shop.clients.has(q.row.id)) return { data: null, error: { code: '23505', message: 'duplicate key value violates unique constraint "shops_pkey"' }, status: 409 };
    if (shop.loseAdd === 0 || shop.addArrives) shop.clients.set(q.row.id, { ...q.row });
    if (shop.loseAdd > 0) { shop.loseAdd -= 1; throw new TypeError('Failed to fetch'); }
    return { data: null, error: null, status: 201 };
  };
  Object.assign(q, {
    insert: (row) => { q.row = row; return q; },
    update: () => { throw new Error('the page changed a customer'); },
    eq: (k, v) => { q.where[k] = v; return q; },
    select: () => q,
    abortSignal: (s) => { q.signal = s; return q; },
    maybeSingle: run,
    then: (ok, no) => run().then(ok, no),
  });
  return q;
});
// convert_sale_to_invoice: all of it or nothing
const convert = vi.hoisted(() => async (_id, { client_id: c }) => {
  shop.asked.push(c);
  const lost = shop.lose.shift();
  const no = (code, message) => ({ error: { code, message, status: 400 } });
  if (lost === 'before') return { error: new TypeError('Failed to fetch') };
  if (shop.bill === 'voided') return no('22023', 'This bill was voided, so a GST invoice cannot be made for it.');
  if (shop.invoice) return { success: true, invoice_number: 'INV/2026-27/0001', already_existed: true };
  if (c && !shop.clients.has(c)) {
    if (shop.oldServer) return no('23503', 'insert or update on table "invoices" violates foreign key constraint "invoices_client_id_fkey"');
    shop.clients.set(c, { id: c, name: 'New Buyer' });
  }
  shop.invoice = { client_id: c };
  return lost === 'after' ? { error: new TypeError('Failed to fetch') } : { success: true, invoice_number: 'INV/2026-27/0001' };
});
const any = vi.hoisted(() => new Proxy({}, { get: (_t, k) => (/loading/i.test(String(k)) ? false : /^(is|has|can)/.test(String(k)) ? () => false : []) }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: clientsTable, rpc: async () => ({ data: [], error: null }) }, restRpc: async () => ({ data: null, error: null }), restInsert: async () => ({}), restUpdate: async () => ({}) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' }, isOwner: true }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', currentTenant: {}, businessProfile: {}, businessType: 'RETAIL', isModuleOn: () => false }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => shop.notes.push(m) }) }));
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({
    sales: [], clients: [], invoices: [], salesReturns: [], loading: false, refetch: () => {},
    convertSaleToInvoice: convert,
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
const VOIDED = 'This bill was voided, so a GST invoice cannot be made for it.';
const listed = () => [...shop.clients.values()].filter((c) => !c.deleted_at);

let dom, root, act;
const submit = async (form = FORM) => { let said = null; await act(async () => { try { await shop.sheet(form); } catch (e) { said = e.message; } }); return said; };
beforeEach(async () => {
  Object.assign(shop, { clients: new Map(), oldServer: false, bill: '', invoice: null, lose: [], loseAdd: 0, addArrives: true, readFails: false, readWaits: null, running: null, refuseAdd: null, asked: [], notes: [], sheet: null, pick: null });
  vi.spyOn(console, 'warn').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: SalesPage } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[{ pathname: '/sales', state: { openSaleId: 'SAL-1' } }]}><SalesPage /></MemoryRouter>); });
  await act(async () => { shop.pick({ id: 'SAL-1', totalAmount: 100 }); });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe.each([['a server with 20270284', false], ['a server without it', true]])('Issue GST invoice for a new customer, %s', (_n, oldServer) => {
  beforeEach(() => { shop.oldServer = oldServer; });
  it('made: one customer, on the invoice', async () => {
    expect(await submit()).toBe(null);
    expect(listed().map((c) => c.id)).toEqual([shop.invoice.client_id]);
    expect(shop.invoice.client_id).toMatch(/^CLI/);
    expect(shop.notes.join()).not.toMatch(/was added/);
  });
  it('refused: the sentence is shown and nobody is added', async () => {
    shop.bill = 'voided';
    expect(await submit()).toBe(VOIDED);
    expect(listed()).toEqual([]);
    expect(shop.notes.join()).not.toMatch(/was added/);
  });
  it('the bill had its invoice already: nobody is added', async () => {
    shop.invoice = { client_id: null };
    expect(await submit()).toBe(null);
    expect(listed()).toEqual([]);
  });
  it('the answer is lost, before or after the invoice was made: the next try is the same customer', async () => {
    shop.lose = ['before', 'after', undefined];
    if (oldServer) shop.lose = ['before', undefined, 'after', undefined];
    expect(await submit()).toMatch(/Failed to fetch/);
    expect(await submit()).toMatch(/Failed to fetch/);
    expect(await submit()).toBe(null);
    expect(new Set(shop.asked).size).toBe(1);
    expect(listed().map((c) => c.id)).toEqual([shop.invoice.client_id]);
  });
  it('a customer picked from the list goes as they are', async () => {
    shop.clients.set('C1', { id: 'C1' });
    shop.bill = 'voided';
    await submit({ ...FORM, client_id: 'C1' });
    expect(shop.asked).toEqual(['C1']);
    expect(listed()).toHaveLength(1);
  });
});

describe('a server without 20270284', () => {
  beforeEach(() => { shop.oldServer = true; });
  it('the answer to adding the customer is lost, three times: still one customer', async () => {
    shop.loseAdd = 3;
    shop.lose = [undefined, 'before', undefined, undefined];
    expect(await submit()).toMatch(/Failed to fetch/);
    expect(await submit()).toBe(null);
    expect(listed().map((c) => c.id)).toEqual([shop.invoice.client_id]);
  });
  it('added, no answer, then refused: the customer stays and the page says so', async () => {
    shop.lose = [undefined, 'before'];
    expect(await submit()).toMatch(/Failed to fetch/);
    expect(shop.notes).toEqual([]);
    shop.bill = 'voided';
    expect(await submit()).toBe(VOIDED);
    expect(listed()).toHaveLength(1);
    expect(shop.notes.join()).toMatch(/New Buyer was added to your customers, but is not on a GST invoice/);
  });
  it.each([
    ['the customer arrived: says that they were added', true, false, /New Buyer was added to your customers/],
    ['nobody arrived: says nothing about them', false, false, null],
    ['and they cannot be read: says that it could not be confirmed', false, true, /could not be confirmed whether New Buyer was added/],
  ])('adding got no answer, then refused; %s', async (_n, arrives, unread, says) => {
    Object.assign(shop, { loseAdd: 1, addArrives: arrives, lose: [undefined, 'before'] });
    expect(await submit()).toMatch(/Failed to fetch/);
    Object.assign(shop, { bill: 'voided', readFails: unread });
    expect(await submit()).toBe(VOIDED);
    expect(listed()).toHaveLength(arrives ? 1 : 0);
    if (says) expect(shop.notes.join()).toMatch(says);
    else expect(shop.notes.join()).not.toMatch(/to your customers/);
  });
  describe('a customer read that does not answer', () => {
    // one try: how long until the sheet says something, on a clock that is moved by hand
    const timed = async () => {
      let said, ms = 0;
      const p = shop.sheet(FORM).then(() => { said = null; }, (e) => { said = e.message; });
      while (said === undefined && ms < 40000) { await act(async () => { await vi.advanceTimersByTimeAsync(100); }); ms += 100; }
      if (said === undefined) throw new Error('the sheet said nothing for 40 s');
      await p;
      return { said, ms };
    };
    let answer;
    beforeEach(() => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      shop.readWaits = new Promise((r) => { answer = r; });
    });
    afterEach(() => vi.useRealTimers());

    it('refused in the same try: said at once, and what became of the customer when the read answers', async () => {
      Object.assign(shop, { loseAdd: 1, lose: [undefined] });
      const real = shop.clients.set.bind(shop.clients);
      shop.clients.set = (k, v) => { shop.bill = 'voided'; return real(k, v); };   // voided while they are added
      const { said, ms } = await timed();
      expect(said).toBe(VOIDED);
      expect(ms).toBeLessThan(300);
      expect(shop.notes.join()).not.toMatch(/to your customers/);
      await act(async () => { answer(); await vi.advanceTimersByTimeAsync(10); });
      expect(shop.notes.join()).toMatch(/New Buyer was added to your customers/);
    });
    it('refused in the next try: the read before it waits 3 seconds at most', async () => {
      Object.assign(shop, { loseAdd: 1, lose: [undefined, 'before'] });
      await timed();
      shop.bill = 'voided';
      const { said, ms } = await timed();
      expect(said).toBe(VOIDED);
      expect(ms).toBeLessThan(3500);
    });
    it('deleted on another device while the late read still runs: the next try asks afresh', async () => {
      Object.assign(shop, { loseAdd: 1, lose: [undefined] });
      const real = shop.clients.set.bind(shop.clients);
      shop.clients.set = (k, v) => { shop.bill = 'voided'; return real(k, v); };
      await timed();
      shop.clients.set = real;
      const [first] = listed();
      first.deleted_at = '2026-12-24T10:00:00Z';
      Object.assign(shop, { bill: '', readWaits: Promise.resolve() });   // put back; reads answer again, the old one does not
      expect((await timed()).said).toBe(null);
      expect(shop.invoice.client_id).not.toBe(first.id);
    });
    it('the next try made the invoice before the read answered: nothing is said about them', async () => {
      Object.assign(shop, { loseAdd: 1, lose: [undefined, 'before'] });
      await timed();
      shop.bill = 'voided';
      await timed();
      shop.bill = '';   // put back
      expect((await timed()).said).toBe(null);
      await act(async () => { answer(); await vi.advanceTimersByTimeAsync(10); });
      expect(shop.notes.join()).not.toMatch(/to your customers/);
    });
  });
  it('the person deleted that customer meanwhile: the next try does not name them', async () => {
    shop.lose = [undefined, 'before'];
    await submit();
    const [first] = listed();
    first.deleted_at = '2026-12-24T10:00:00Z';
    expect(await submit()).toBe(null);
    expect(shop.invoice.client_id).not.toBe(first.id);
    expect(listed().map((c) => c.id)).toEqual([shop.invoice.client_id]);
  });
  it('the customer may not be added: the invoice is made without one, as before', async () => {
    shop.refuseAdd = { code: '42501', message: 'not allowed' };
    expect(await submit()).toBe(null);
    expect(shop.invoice).toEqual({ client_id: null });
    expect(listed()).toEqual([]);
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
