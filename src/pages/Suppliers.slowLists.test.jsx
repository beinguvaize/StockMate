import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';

/**
 * The Suppliers page of a local-first web shop in a browser with no saved
 * copy: the device's copy answers first, and empty. The real hooks and cache
 * run; only the server is fake, and each list can be slow or refused.
 */
const T = 'shop-a';
const now = new Date().toISOString();
const row = (o) => ({ tenant_id: T, deleted_at: null, created_at: now, updated_at: now, ...o });
const one = row({ id: 's1', name: 'Supplier One' });
const two = row({ id: 's2', name: 'Supplier Two' });
const bill = (over = {}) => row({ id: 'p1', supplier_id: 's1', supplier_name: 'Supplier One', date: now.slice(0, 10), payment_type: 'CREDIT', total_amount: 5000, paid_amount: 1000, bill_no: 'B-1', ...over });

let dom; let act; let root; let pg; const slow = {}; const refuse = {};
const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const until = async (ok, ms = 4000) => { for (let i = 0; i < ms / 50 && !ok(); i++) await wait(50); };   // eslint-disable-line no-await-in-loop
const page = () => document.body.textContent.replace(/\s+/g, ' ');
const props = (el) => el?.[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const all = (n, ok) => [...(n.childNodes || [])].flatMap((c) => [...(ok(c) ? [c] : []), ...all(c, ok)]);
const button = (text) => all(document.body, (n) => n.nodeName?.toLowerCase() === 'button' && (n.textContent || '').trim() === text).at(-1);
/** Show every supplier (none is "Owing" before the bills are read), and press Delete on the first. */
const pressDelete = async () => {
  await until(() => all(document.body, (n) => /^All\s*[12]$/.test((n.textContent || '').trim()) && props(n)?.onClick).length);
  await act(async () => { props(all(document.body, (n) => /^All\s*[12]$/.test((n.textContent || '').trim()) && props(n)?.onClick)[0]).onClick({}); });
  await act(async () => { props(all(document.body, (n) => n.nodeName?.toLowerCase() === 'button' && n.textContent.trim() === 'Delete supplier')[0]).onClick({}); });
};
const hold = () => button('Hold to delete supplier');
/** Keep a list's answer back until let go. */
const holdBack = (table) => { let go; slow[table] = new Promise((r) => { go = r; }); return () => { slow[table] = null; go(); }; };

const open = async (rows) => {
  vi.resetModules();
  globalThis.indexedDB = new IDBFactory();
  dom = installMiniDom();
  window.location.pathname = '/suppliers';   // reads wait only while the Dashboard opens
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: true, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  pg = fakePostgrest({ clients: [], employees: [], users: [], supplier_payments: [], purchase_returns: [], ...rows });
  globalThis.fetch = async (...a) => {
    const table = String(a[0]?.url || a[0]).match(/\/rest\/v1\/(\w+)/)?.[1];
    if ((a[1]?.method || 'GET') === 'GET') {
      await slow[table];
      if (refuse[table]) return new Response('{"message":"permission denied"}', { status: 403 });
    }
    return pg.fetch(...a);
  };
  globalThis.React = React;
  vi.doMock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: T, businessProfile: { currencySymbol: '₹' } }) }));
  vi.doMock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
  vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
  vi.doMock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
  // The list's own delete menu, without its pop-up.
  vi.doMock('../components/ui/RowMenu', () => ({
    RowMenu: ({ children }) => (typeof children === 'function' ? children(() => {}) : children),
    MenuItem: ({ children, onClick }) => <button onClick={onClick}>{children}</button>, MenuRule: () => null,
  }));
  const mode = await import('../lib/offline/mode.js');
  mode.configureLocalFirst(T);
  expect(mode.localFirstEnabled()).toBe(true);
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Suppliers } = await import('./Suppliers.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><Suppliers /></MemoryRouter>); });
};

beforeEach(() => {
  for (const o of [slow, refuse]) for (const k of Object.keys(o)) delete o[k];
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

const NOTICE = 'not on the suppliers list';

describe('nothing saved in this browser', () => {
  it('a slow supplier list: no notice about a supplier who was never deleted', async () => {
    const go = holdBack('suppliers');
    await open({ suppliers: [one], purchases: [bill()] });
    await wait(600);
    expect(pg.requests.some((r) => r.table === 'purchases')).toBe(true);
    expect(page()).not.toContain(NOTICE);
    go();
    await until(() => page().includes('Supplier One'));
    expect(page()).toContain('Supplier One');
    await wait(200);
    expect(page()).not.toContain(NOTICE);
    expect(page()).not.toContain('Could not check');
  }, 20_000);

  it('a refused supplier list: says it could not check, never that the supplier is gone; Try again reads it', async () => {
    refuse.suppliers = true;
    await open({ suppliers: [one], purchases: [bill()] });
    await until(() => page().includes('Could not check'));
    expect(page()).toContain('Could not check for unpaid bills');
    expect(page()).not.toContain(NOTICE);
    refuse.suppliers = false;
    await act(async () => { props(button('Try again')).onClick({}); });
    await until(() => page().includes('Supplier One') && !page().includes('Could not check'));
    expect(page()).not.toContain('Could not check');
    expect(page()).not.toContain(NOTICE);
  }, 20_000);

  it('both answered: the bill of a supplier not on the list is said', async () => {
    await open({ suppliers: [two], purchases: [bill()] });
    await until(() => page().includes(NOTICE));
    expect(page()).toContain('1 unpaid bill of Supplier One (₹4,000.00) is from a supplier who is not on the suppliers list');
  }, 20_000);

  it('slow bills: Delete is held, and the open dialog says what is unpaid when they arrive', async () => {
    const go = holdBack('purchases');
    await open({ suppliers: [one, two], purchases: [bill()] });
    await pressDelete();
    expect(page()).toContain('Delete Supplier One?');
    await wait(600);
    expect(props(hold()).disabled).toBe(true);
    expect(page()).toContain('Reading their bills first');
    go();
    await until(() => page().includes('is not paid'));
    expect(page()).toContain('1 bill from Supplier One is not paid: ₹4,000.00.');
    expect(props(hold()).disabled).toBe(false);
  }, 20_000);

  it('refused bills: Delete stays held and says why', async () => {
    refuse.purchases = true;
    await open({ suppliers: [one, two], purchases: [bill()] });
    await until(() => page().includes('Could not check'));
    await pressDelete();
    expect(props(hold()).disabled).toBe(true);
    expect(page()).toContain('Could not check what is unpaid to Supplier One');
    expect(page()).toContain('Delete waits until their bills can be read.');
  }, 20_000);

  it('the only supplier is deleted: the unpaid bill is said straight after', async () => {
    await open({ suppliers: [one], purchases: [bill()] });
    await until(() => button('Delete supplier'));
    await act(async () => { props(button('Delete supplier')).onClick({}); });
    await until(() => hold() && !props(hold()).disabled);
    await act(async () => { props(hold()).onPointerDown({}); });
    pg.db.suppliers[0].deleted_at = now;
    await wait(1700);
    await until(() => page().includes(NOTICE));
    expect(page()).toContain(NOTICE);
  }, 20_000);
});
