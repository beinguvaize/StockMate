import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach, afterAll } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';

/**
 * A note of a client payment without a clear answer holds the next PAYMENT of that
 * client. It never touches a SALE to them: the real sales page, register, useSales,
 * usePeople and send queue, with no note, one that is still unanswered, one that was
 * checked, one still on its way and one older than a day. What is sent, what is kept
 * on the device, the bill's number, the slip and the saved step must be the same, in
 * a shop that saves on the device first and in one that asks the server first.
 */
const T = 'T1';
const CLIENT = { id: 'c1', tenant_id: T, name: 'Kaveri Caterers', outstanding_balance: 3000, updated_at: '2026-12-01T00:00:00Z' };
const slips = vi.hoisted(() => []);
vi.mock('../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' }, isOwner: true }) }));
vi.mock('../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({
    currentTenantId: 'T1', currentTenant: { id: 'T1', plan: 'PRO' }, businessType: 'RETAIL', isModuleOn: () => false,
    businessProfile: { tax_mode: 'EXCLUSIVE', state: 'Kerala', currencySymbol: '₹' },
  }),
}));
vi.mock('../../hooks/useInventory', () => ({
  useInventory: () => ({ products: [{ id: 'p', name: 'Rice', stock: 1e6, price: 100, taxRate: 18, unit: 'PCS' }], inventoryBalances: [], inventoryLocations: [], loading: false, refetch: () => {}, refreshStock: async () => ({ ok: true }) }),
}));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../hooks/useTables', () => ({ useTables: () => ({ tables: [], openTabs: [] }) }));
vi.mock('../../hooks/useKOT', () => ({ useKOT: () => ({}) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({}) }));
vi.mock('../../hooks/useOrders', () => ({ useOrders: () => ({}) }));
vi.mock('../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('../../components/TopBarSlot', () => ({ default: () => null }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: () => null }));
vi.mock('./components/CashBillPrint', () => ({ default: ({ sale }) => { slips.push(JSON.stringify(sale)); return null; } }));
globalThis.React = React;

const pg = fakePostgrest({}, { rpc: { process_sale: () => ({ ok: true }) } });
let dom; let root; let act; let mode; let outbox; let cache; let notes; let Page; let R;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const text = () => dom.document.body.textContent;
const button = (starts) => walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.trim().startsWith(starts))[0];
const wait = (ms = 5) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const until = async (ready, what) => { for (let i = 0; !ready(); i += 1) { if (i > 600) throw new Error(`waited for ${what}: ${text()}`); await wait(); } };
const press = (b) => act(async () => { await props(button(b)).onClick({ preventDefault() {}, stopPropagation() {} }); });
const key = (k) => act(async () => { window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false }); });

beforeAll(async () => {
  dom = installMiniDom();
  window.location.pathname = '/sales';   // on '/' the lists wait for the Dashboard's figures (lib/readLane)
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 (Macintosh) Chrome/131', platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 10 * 365 * 86400, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = pg.fetch;
  ({ act } = await import('react'));
  mode = await import('../../lib/offline/mode.js'); outbox = await import('../../lib/offline/outbox.js');
  cache = await import('../../lib/offline/cache.js'); notes = await import('../../lib/unsurePayments.js');
  R = { ...await import('react-dom/client'), ...await import('react-router-dom') };
  ({ default: Page } = await import('./index.jsx'));
});
afterAll(() => { dom.cleanup(); vi.unstubAllEnvs(); });
beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}); });
afterEach(async () => { await act(async () => root?.unmount()); root = null; vi.restoreAllMocks(); });

const LOST = { id: 'p0', amount: 1000, method: 'CASH', date: '2026-12-01', error: Object.assign(new Error('no answer'), { status: 504 }) };
const NOTES = {
  'no note': () => {},
  'an unanswered one': () => notes.keepPending(T, 'c1', LOST),
  'a checked one': () => notes.keepPending(T, 'c1', { ...LOST, checked: true }),
  'one still on its way': () => notes.keepSending(T, 'c1', LOST),
  'one two days old': () => {
    notes.keepPending(T, 'c1', LOST);
    const k = Object.keys(localStorage).find((x) => x.startsWith('sm:unsure-payment:')) || `sm:unsure-payment:${T}:c1`;
    const v = JSON.parse(localStorage.getItem(k)); for (const f of ['at', 'time', 'sentAt']) if (v[f]) v[f] -= 2 * 86400000;
    localStorage.setItem(k, JSON.stringify(v));
  },
};

/** One bill of ₹118 to the client, sold and printed; everything it left behind, its id as X. */
async function sell(deviceFirst, note) {
  localStorage.setItem('sm.localFirst', deviceFirst ? 'on' : 'off');
  outbox.setActiveOwner(T); mode.configureLocalFirst(T);
  await cache.clearAll(); for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
  for (const k of Object.keys(pg.db)) delete pg.db[k];
  pg.db.clients = [{ ...CLIENT }]; pg.db.sales = []; pg.reset(); if (deviceFirst) await cache.putRecords('clients', [CLIENT]); slips.length = 0;
  notes.clearAllPending(); NOTES[note]();
  sessionStorage.setItem('estimate_cart', JSON.stringify({ items: [{ id: 'p', name: 'Rice', rate: 100, qty: 1, taxRate: 18 }] }));
  root = R.createRoot(dom.container);
  await act(async () => { root.render(<R.MemoryRouter><Page /></R.MemoryRouter>); });
  const row = () => walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.includes('Kaveri Caterers'))[0];
  // The list may still be loading: F3 again once the register is drawn anew.
  for (let i = 0; !row() && i < 300; i += 1) { await wait(); if (!row() && !button('Walk-in, no client')) await key('F3'); }
  expect(row(), 'the client in the list').toBeTruthy();
  await act(async () => { const p = props(row()); (p.onClick || p.onMouseDown)({ preventDefault() {}, stopPropagation() {} }); });
  expect(text()).not.toContain('Walk-in customerNo client');
  await key('F10'); await wait(); await key('Enter');
  await until(() => button('Print receipt'), 'the saved step');
  await press('Print receipt'); await until(() => slips.length, 'the slip');
  const sent = pg.requests.filter((r) => r.method !== 'GET' && r.table !== 'rpc/can_refund').map((r) => [r.method, r.table, r.params, r.body]);
  const queued = (await outbox.allOps()).map((o) => [o.table, o.type, o.payload, o.tenantId]);
  const id = JSON.parse(slips[0]).id;
  const plain = (v) => JSON.parse(JSON.stringify(v).replaceAll(id, 'X').replaceAll(id.slice(-6).toUpperCase(), 'x').replace(/\d{4}-\d\d-\d\dT[\d:.]+(Z|\+[\d:]+)/g, 'time'));
  return { id, left: plain({ sent, queued, slip: JSON.parse(slips[0]), step: text().replace(/\d\d?:\d\d( ?[ap]m)?/gi, 'time') }) };
}

describe.each([['a shop that asks the server first', false], ['a shop that saves on the device first', true]])('%s: a sale to a client with a payment note', (_n, deviceFirst) => {
  it('is the same sale with every kind of note as with none', { timeout: 20_000 }, async () => {
    const none = await sell(deviceFirst, 'no note');
    const bill = deviceFirst ? none.left.queued.find(([t]) => t === 'process_sale')[2] : none.left.sent.find(([, t]) => t === 'rpc/process_sale')[3];
    expect(bill).toMatchObject({ p_id: 'X', p_shop_id: 'c1', p_total_amount: 118 });
    expect(deviceFirst ? none.left.sent : none.left.queued).toEqual([]);
    for (const note of Object.keys(NOTES).slice(1)) {
      await act(async () => root.unmount());
      const one = await sell(deviceFirst, note);
      expect(notes.pendingPayment(T, 'c1'), note).toMatchObject({ id: 'p0', amount: 1000 });   // the note was there, and stays
      expect(one.left, note).toEqual(none.left);
      expect(one.id.replace(/[\dA-Z]/gi, '9')).toBe(none.id.replace(/[\dA-Z]/gi, '9')); expect(one.id).not.toBe(none.id);
    }
  });

  it('the older-dues window opens only after the bill is saved, and Skip closes it with a note there', async () => {
    const { left } = await sell(deviceFirst, 'an unanswered one');
    const before = pg.requests.filter((r) => r.method !== 'GET').length; const ops = (await outbox.allOps()).length;
    await press('Collect payment');
    expect(text()).toContain("Couldn't confirm"); expect(props(button('Collect ₹')).disabled).toBe(true);
    await press('Skip');
    expect(button('Skip')).toBeUndefined(); expect(button('Print receipt')).toBeTruthy();
    expect(pg.requests.filter((r) => r.method !== 'GET')).toHaveLength(before); expect(await outbox.allOps()).toHaveLength(ops);
    expect(left.slip.id).toBe('X');
  });
});
