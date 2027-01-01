import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * A payment queued on the device that the server refuses: said on the invoice,
 * in the list and in Sync Diagnostics from the first refusal. The outbox, the
 * sync and the pages are the real ones; only the server and the lists are made up.
 */
const T = 'shop-a';
const NO = 'This bill is already paid in full. Nothing was recorded.';
const inv = (n, o) => ({ id: `INV-S${n}`, sale_id: `S${n}`, invoice_number: `W/26-27/${n}`, tenant_id: T, client_id: null, client_name: 'Walk-in', invoice_date: '2026-12-20', grand_total: 500, paid_amount: 500, payment_status: 'PAID', items: [], ...o });
const INVOICES = [inv(1, { client_id: 'C1', client_name: 'Client One' }), inv(2), inv(3)];

let dom; let act; let root; let outbox; let sync; let answer; let sent;
const page = () => document.body.textContent.replace(/\s+/g, ' ');
const wait = (ms = 60) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const count = (text) => page().split(text).length - 1;
const refusal = (body, status = 400) => () => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
const pay = (saleId, amount) => outbox.enqueue({ table: 'settle_sale_payment', type: 'rpc', payload: { p_sale_id: saleId, p_amount: amount, p_tenant_id: T, p_method: 'CASH', p_op_id: `op-${saleId}` } });

beforeEach(async () => {
  vi.resetModules();
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  globalThis.indexedDB = new IDBFactory();
  dom = installMiniDom();
  globalThis.React = React;
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: true, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  answer = refusal({ code: '23514', message: NO }); sent = 0;
  globalThis.fetch = async (url) => {
    if (String(url?.url || url).includes('/rpc/settle_')) { sent += 1; return answer(); }
    return new Response('[]', { status: 200, headers: { 'content-type': 'application/json' } });
  };
  vi.doMock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: T, currentTenant: { plan: 'PRO' }, businessProfile: { name: 'Test Shop' } }) }));
  vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
  vi.doMock('../hooks/useSales', () => ({ useSales: () => ({ invoices: INVOICES, salesReturns: [], loading: false, recordInvoicePayment() {}, enqueueIrn() {}, refetch() {} }) }));
  vi.doMock('../hooks/usePeople', () => ({ usePeople: () => ({ clients: [{ id: 'C1', name: 'Client One' }], users: [] }) }));
  vi.doMock('../hooks/useEstimates', () => ({ useEstimates: () => ({ estimates: [] }) }));
  (await import('../lib/offline/mode.js')).configureLocalFirst(T);
  outbox = await import('../lib/offline/outbox.js');
  sync = await import('../lib/offline/syncEngine.js');
  outbox.setActiveOwner(T);
  ({ act } = await import('react'));
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

const open = async (path) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route } = await import('react-router-dom');
  const { default: Invoices } = await import('./Invoices.jsx');
  const { default: InvoiceDetail } = await import('./invoices/InvoiceDetail.jsx');
  const { default: SyncDiagnostics } = await import('./SyncDiagnostics.jsx');
  root = createRoot(dom.container);
  await act(async () => {
    root.render(<MemoryRouter initialEntries={[path]}><Routes>
      <Route path="/invoices" element={<Invoices />} /><Route path="/invoices/:invoiceId" element={<InvoiceDetail />} />
      <Route path="/sync-diagnostics" element={<SyncDiagnostics />} />
    </Routes></MemoryRouter>);
  });
  await wait();
};
const syncNow = () => act(async () => { await sync.syncNow(); });

describe('a payment the server refuses', () => {
  it('the list says so after the first refusal, on that invoice only', async () => {
    await pay('S2', 300);
    await open('/invoices');
    expect(page()).not.toContain('Payment not recorded');   // still on its way
    await syncNow(); await wait();
    expect(sent).toBe(1);
    expect(count('Payment not recorded')).toBe(1);
  });

  it('the invoice says how much, why, which and whose; nothing is removed', async () => {
    await pay('S1', 300);
    await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('Payment of ₹300.00 not recorded');
    expect(page()).toContain(`The server refused it: “${NO}”`);
    expect(page()).toContain('Invoice W/26-27/1 · Client One · taken on this device');
    expect(page()).toContain('tried again at each sync');
    expect(await outbox.allOps()).toHaveLength(1);
  });

  it('it goes when the server takes the payment', async () => {
    await pay('S1', 300);
    await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('not recorded');
    answer = refusal(null, 200);
    await syncNow(); await wait();
    expect(await outbox.allOps()).toHaveLength(0);
    expect(page()).not.toContain('not recorded');
  });

  it('a dropped line, a busy server or another shop: nothing is said', async () => {
    answer = () => { throw new TypeError('Failed to fetch'); };
    await pay('S1', 300); await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).not.toMatch(/not recorded|not confirmed/);
    answer = refusal({ code: '57014', message: 'canceling statement due to statement timeout' }, 500);
    await syncNow(); await wait();
    expect((await outbox.allOps())[0].lastError).toContain('statement timeout');
    expect(page()).not.toMatch(/not recorded|not confirmed/);
    answer = refusal({ code: '23514', message: NO });
    await syncNow(); await wait();
    expect(page()).toContain('not recorded');
    outbox.setActiveOwner('shop-b');
    await act(async () => root.unmount()); await open('/invoices/INV-S1');
    expect(page()).not.toContain('not recorded');
  });

  it.each([
    ['access switched off', { code: 'P0001', message: 'Access denied' }],
    ['no permission', { code: '42501', message: 'permission denied for function settle_sale_payment' }],
    ['already saved', { code: '23505', message: 'duplicate key value violates unique constraint "processed_ops_pkey"' }],
  ])('the answer was lost, then a no about something else (%s): not confirmed', async (_, body) => {
    answer = () => { throw new TypeError('Failed to fetch'); };   // it can have landed
    await pay('S1', 300); await syncNow();
    answer = refusal(body); await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('Payment of ₹300.00 not confirmed');
    expect(page()).toContain('It may already be recorded: check before taking the money again.');
    expect(page()).not.toContain('not recorded');
  });

  it('a refusal, then a lost connection: not confirmed', async () => {
    await pay('S1', 300); await syncNow();
    answer = () => { throw new TypeError('Failed to fetch'); };
    await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('not confirmed');
    expect(page()).not.toMatch(/not recorded|already paid in full/);
  });

  const LATER = [
    ['502', refusal('Bad gateway', 502)], ['503', refusal({ message: 'Service unavailable' }, 503)], ['504', refusal({ message: 'upstream request timeout' }, 504)],
    ['a database timeout', refusal({ code: '57014', message: 'canceling statement due to statement timeout' }, 500)],
    ['an expired session', refusal({ code: 'PGRST301', message: 'JWT expired' }, 401)],
    ["Safari's lost connection", () => { throw new TypeError('Load failed'); }],
  ];
  it.each(LATER)('a refusal, then %s: the warning stays, as not confirmed', async (_, next) => {
    await pay('S1', 300); await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('not recorded');
    answer = next; await syncNow(); await wait();
    expect(page()).toContain('Payment of ₹300.00 not confirmed');
    expect(page()).toContain('It may already be recorded: check before taking the money again.');
    expect(page()).not.toMatch(/not recorded|already paid in full/);
    answer = refusal({ code: '23514', message: NO }); await syncNow(); await wait();
    expect(page()).toContain('not recorded');
    answer = refusal(null, 200); await syncNow(); await wait();
    expect(page()).not.toMatch(/not recorded|not confirmed/);
  });

  it('refused, then a busy server, with no invoice open: the invoice still says it, after a reload too', async () => {
    const stop = (await import('../lib/refusalNotes.js')).watchRefusals();
    await pay('S1', 300); await pay('S2', 200); await syncNow(); await wait();
    answer = refusal({ message: 'Service unavailable' }, 503); await syncNow(); await wait();
    stop();
    await open('/invoices');
    expect(count('Payment not confirmed')).toBe(2);
    answer = refusal(null, 200); await syncNow(); await wait();
    expect(page()).not.toMatch(/not recorded|not confirmed/);
  });

  it.each([['the shop is known at once', false], ['the shop is known a moment later, as when the app opens', true]])(
    'refused and closed before it was noted, then a busy server first (%s): still said', async (_, later) => {
      await pay('S1', 300); await syncNow();   // nothing is watching: as if closed right then
      const mode = await import('../lib/offline/mode.js');
      if (later) mode.configureLocalFirst(null);
      const stop = (await import('../lib/refusalNotes.js')).watchRefusals();
      if (later) { await wait(); mode.configureLocalFirst(T); }
      await wait();
      answer = refusal({ message: 'Service unavailable' }, 503); await syncNow(); await wait();
      stop();
      await open('/invoices/INV-S1');
      expect(page()).toContain('Payment of ₹300.00 not confirmed');
    });

  it('given up on a busy server, then a lost connection: the warning stays', async () => {
    answer = refusal({ message: 'Service unavailable' }, 503);
    await pay('S1', 300);
    for (let i = 0; i < 12; i += 1) await syncNow();
    await open('/invoices/INV-S1');
    expect(page()).toContain('not confirmed');
    answer = () => { throw new TypeError('Failed to fetch'); };
    await syncNow(); await wait();
    expect((await outbox.allOps())[0].status).toBe('PENDING');
    expect(page()).toContain('not confirmed');
  });

  it('after many refusals it is still sent at each sync, and the band says so', async () => {
    await pay('S1', 300);
    for (let i = 0; i < 12; i += 1) await syncNow();
    expect((await outbox.allOps())[0].status).toBe('FAILED');
    await syncNow();
    expect(sent).toBe(13);
    await open('/invoices/INV-S1');
    expect(page()).toContain('tried again at each sync');
    expect(page()).not.toContain('no longer');
  });

  it('Sync Diagnostics names the invoice and the customer', async () => {
    const { putRecords } = await import('../lib/offline/cache.js');
    await putRecords('invoices', INVOICES); await putRecords('clients', [{ id: 'C1', name: 'Client One', tenant_id: T }]);
    await pay('S1', 300);
    await syncNow();
    await open('/sync-diagnostics');
    expect(page()).toContain('Payment on bill W/26-27/1'); expect(page()).toContain('Client One · ');
    expect(page()).toContain(NO);
  });
});
