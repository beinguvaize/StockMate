import 'fake-indexeddb/auto';
import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/** Sync Diagnostics, pressed as a person does: the real page, queue, sync and device copy; only the server is made up. */
const T = 'shop-a';
const NO = 'NEGATIVE_STOCK_BLOCKED: Rice has 1 in stock and this bill needs 2';
let dom; let act; let root; let outbox; let cache; let server;

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
async function serve(url, init = {}) {
  const u = new URL(String(url?.url || url));
  const table = u.pathname.split('/').pop();
  if (!u.pathname.startsWith('/rest/')) return json({});
  const body = init.body ? JSON.parse(init.body) : null;
  if (table === 'current_tenant_id') return json(server.who);
  if (u.pathname.includes('/rpc/')) {
    server.sent.push(`${table} ${body.p_id}`);
    if (server.no.includes(body.p_id)) return json({ code: '23514', message: NO }, 400);
    if (table === 'process_sale') server.sales.push({ id: body.p_id, tenant_id: T, totalAmount: body.p_total_amount });
    return json({ success: true });
  }
  const id = (u.searchParams.get('id') || '').replace(/^eq\./, '');
  const rows = (server[table] || []).filter((r) => !id || r.id === id);
  if ((init.method || 'GET') !== 'GET') { server.sent.push(`${table} ${id}`); return json(rows.map((r) => ({ id: r.id }))); }
  if (id && table === 'sales') await server.onAsk?.();
  return json(rows);
}
const body = () => document.body.textContent.replace(/\s+/g, ' ');
const wait = (ms = 60) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const buttons = (n = document.body, out = []) => { if (n.nodeName === 'BUTTON') out.push(n); n.childNodes?.forEach((c) => buttons(c, out)); return out; };
const propsOf = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps$'))];
const find = (label) => buttons().filter((b) => b.textContent.trim() === label).at(-1);
const press = async (label) => { await act(async () => { propsOf(find(label)).onClick({ preventDefault() {}, stopPropagation() {} }); }); await wait(); };
const add = (table, payload, type = 'rpc') => outbox.enqueue({ table, type, payload });
const bill = (id, number) => add('process_sale', { p_id: id, p_tenant_id: T, p_shop_id: 'C1', p_total_amount: 1840, p_bill_no: number, p_items: [] });
/** Given up by the sync after six tries. */
const refuse = async (opId, lastCode = 'DB-03') => { for (let i = 1; i <= 6; i += 1) await outbox.bumpAttempts(opId, { lastError: NO, lastCode, status: i < 6 ? 'PENDING' : 'FAILED' }); };
const left = async () => (await outbox.readAllOpsStrict()).map((o) => o.payload.p_id || o.payload.id);

beforeEach(async () => {
  vi.resetModules();
  for (const m of ['error', 'warn', 'info']) vi.spyOn(console, m).mockImplementation(() => {});
  globalThis.indexedDB = new IDBFactory();
  dom = installMiniDom(); globalThis.React = React;
  const locks = { request: async (_n, _o, fn) => fn({}) };
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: true, language: 'en', locks }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  server = { who: T, sent: [], no: ['B1', 'B2'], onAsk: null, sales: [{ id: 'OLD', tenant_id: T, totalAmount: 5 }], client_payments: [{ id: 'CP0', tenant_id: T }], expenses: [{ id: 'E0', tenant_id: T }] };
  globalThis.fetch = serve;
  vi.doMock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: T, businessProfile: { currencySymbol: '₹' } }) }));
  vi.doMock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { name: 'Ravi' } }) }));
  (await import('../lib/offline/mode.js')).configureLocalFirst(T);
  outbox = await import('../lib/offline/outbox.js'); cache = await import('../lib/offline/cache.js');
  outbox.setActiveOwner(T);
  await cache.putRecords('clients', [{ id: 'C1', name: 'Green Leaf Mart', tenant_id: T }]);
  ({ act } = await import('react'));
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

const open = async () => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: SyncDiagnostics } = await import('./SyncDiagnostics.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><SyncDiagnostics /></MemoryRouter>); });
  await wait();
};
/** Day close's rule for its list of refused entries. */
const refusedForDayClose = async () => (await outbox.readAllOpsStrict()).filter((o) => o.status === 'FAILED').length;

describe('Sync Diagnostics: Discard', () => {
  beforeEach(async () => {
    await refuse(await bill('B1', 'INV-0412'));
    await add('settle_client_payment', { p_id: 'CP1', p_tenant_id: T, p_client_id: 'C1', p_amount: 500, p_bills: ['B1'] });
    await add('sales', { id: 'B1', amount_received: 2000 }, 'update');
    await bill('B3', 'INV-0413');
  });

  it('says what is refused, why, and what goes with it; a waiting one has no Discard', async () => {
    await open();
    for (const words of ['1 bill refused, 1 waiting to send.', 'Retry all (4)', 'Sends 2 bills, 1 payment and 1 change.', 'Bill INV-0412', 'Green Leaf Mart', '₹1,840.00',
      'Not enough stock', 'SYNC-03 · DB-03', 'Goes with this bill: a payment of ₹500.00 and 1 change, both waiting.', 'Entered a refused bill again?', 'A waiting entry cannot be discarded.']) expect(body()).toContain(words);
    expect(body()).toContain('Rice has 1 in stock'); expect(buttons().filter((b) => b.textContent.trim() === 'Discard')).toHaveLength(1);
  });

  it('the server does not have it: it goes with its payment and change, the other bill stays, and a note says who', async () => {
    await open(); await press('Discard');
    expect(body()).toContain('Discard bill INV-0412?'); expect(body()).toContain('This cannot be undone.');
    expect(await refusedForDayClose()).toBe(1);
    await press('Discard');
    expect(await left()).toEqual(['B3']); expect(await refusedForDayClose()).toBe(0);
    expect(body()).toContain('Bill INV-0412 discarded. Its payment of ₹500.00 and 1 change went with it.');
    expect(body()).toContain('Discarded on this computer'); expect(body()).toContain('discarded by Ravi'); expect(body()).toContain('Was refused: not enough stock');
    expect(body()).toContain('Sends 1 bill.'); expect(server.sent).toEqual([]);
  });

  it('the server has it: nothing is discarded, it says so, and its payment is sent', async () => {
    server.sales.push({ id: 'B1', tenant_id: T, totalAmount: 1840 });
    await open(); await press('Discard'); await press('Discard'); await wait(200);
    expect(body()).toContain('Nothing was discarded'); expect(body()).toContain('Bill INV-0412 is already saved'); expect(body()).toContain('Do not enter it again.');
    expect(body()).toContain('Its payment of ₹500.00 and its change stay and will be sent.');
    expect(server.sent).toContain('settle_client_payment CP1'); expect(server.sent).not.toContain('process_sale B1');
  });

  it('the server has it, and the rest takes long to send: the answer does not wait', async () => {
    server.sales.push({ id: 'B1', tenant_id: T, totalAmount: 1840 });
    let asked = false;
    globalThis.fetch = (url, init) => (String(url?.url || url).includes('/rpc/settle') ? new Promise(() => { asked = true; }) : serve(url, init));
    await open(); await press('Discard'); await press('Discard'); await wait(200);
    expect(asked).toBe(true); expect(body()).toContain('Bill INV-0412 is already saved'); expect(propsOf(find('OK')).disabled).toBeFalsy();
  });

  it('the sign-in is lost: nothing is discarded, and it says why', async () => {
    server.who = null;
    await open(); await press('Discard'); await press('Discard');
    expect(body()).toContain('Nothing was discarded'); expect(body()).toMatch(/Why: .*sign-in/); expect(await left()).toHaveLength(4);
  });

  it('sent from another tab while the dialog is open: nothing else is touched', async () => {
    await open(); await press('Discard');
    const op = (await outbox.allOps()).find((o) => o.payload.p_id === 'B1'); await outbox.removeOp(op.opId);
    await press('Discard');
    expect(body()).toContain('not in the list any more'); expect(await left()).toEqual(['CP1', 'B1', 'B3']);
  });

  it('no internet: Discard and Retry are off, and it says so', async () => {
    navigator.onLine = false;
    await open();
    expect(body()).toContain('No internet. Discard and Retry are off.'); expect(body()).not.toContain('Entered a refused bill again?');
    for (const label of ['Discard', 'Retry', 'Retry all (4)']) expect(propsOf(find(label)).disabled).toBe(true);
  });

  it('Retry all: one refused again stays refused and can still be discarded', async () => {
    await open(); await press('Retry all (4)'); await wait(200);
    expect(server.sent).toContain('process_sale B3');
    const b1 = (await outbox.allOps()).find((o) => o.table === 'process_sale' && o.payload.p_id === 'B1');
    expect(b1.status).toBe('FAILED'); expect(find('Discard')).toBeTruthy();
  });

  it('Retry of the bill: saved, and what waits behind it follows', async () => {
    server.no = [];
    await open(); await press('Retry'); await wait(200);
    expect(body()).toContain('Bill INV-0412 was sent.'); expect(server.sent.filter((s) => s === 'process_sale B1')).toHaveLength(1); expect(await left()).toEqual([]);
  });
});

describe('Sync Diagnostics: a refused expense', () => {
  it('is asked about like a bill, and goes', async () => {
    await refuse(await add('expenses', { id: 'E1', tenant_id: T, amount: 250, category: 'Tea' }, 'insert'), 'DB-02');
    await open();
    expect(body()).toContain('1 expense refused.'); expect(body()).toContain('press Discard and enter the expense again');
    await press('Discard'); expect(body()).toContain('Discard expense?'); expect(body()).toContain('If the expense was real, enter it again. This cannot be undone.');
    await press('Discard'); expect(body()).toContain('Expense discarded.'); expect(await left()).toEqual([]);
  });
});

describe('Sync Diagnostics: not this shop\'s, not for sure', () => {
  it('another shop\'s refused bill: counted, no details, nothing to press', async () => {
    outbox.setActiveOwner('shop-b'); const opId = await add('process_sale', { p_id: 'X1', p_tenant_id: 'shop-b', p_shop_id: 'C1', p_total_amount: 7, p_items: [] }); await refuse(opId); outbox.setActiveOwner(T);
    await open();
    expect(body()).toContain('Kept for another shop: 1'); expect(body()).not.toContain('Green Leaf Mart'); expect(find('Discard')).toBeUndefined(); expect(find('Retry')).toBeUndefined();
  });
  it('the server never said no: Retry only', async () => {
    await refuse(await bill('B1', 'INV-0412'), 'NET-03'); await open();
    expect(body()).toContain('it may be saved already'); expect(find('Discard')).toBeUndefined(); expect(find('Retry')).toBeTruthy();
  });
});
