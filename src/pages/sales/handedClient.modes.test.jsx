import 'fake-indexeddb/auto';
import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { emptyDevice } from '../../test/calm.js';

/**
 * New sale with the real sales hook, server first and device first: what a
 * plain bill and a bill whose client is on the list ask of the server, in
 * which order, when the register opens, and the sale that is sent. The
 * snapshots were taken from the page before it waited for a client handed
 * over: they must not change.
 */
const ASHA = { id: 'C1', tenant_id: 'T1', name: 'Asha Stores', state: 'Kerala', outstanding_balance: 0 };
const srv = vi.hoisted(() => ({ first: 'server', lists: {}, one: null, trace: [], sent: [], down: false }));
const from = vi.hoisted(() => (table) => {
  const q = { ids: null, one: false };
  const run = async () => {
    const asks = (q.one ? `one of ${table} ${q.where.id}` : `${table}${q.ids ? ' by id' : ''}`);
    // The register's own batch look-up goes again each time it is drawn: once is enough here.
    if (srv.trace.at(-1) !== asks) srv.trace.push(asks);
    if (srv.down) return { data: null, error: new TypeError('Failed to fetch') };
    if (q.one) return { data: srv.one, error: null };
    return { data: q.ids ? [] : (srv.lists[table] || []), error: null };
  };
  q.where = {};
  for (const m of ['select', 'order', 'limit', 'range', 'or', 'gt', 'gte', 'lt', 'lte', 'neq', 'not', 'is', 'abortSignal']) q[m] = () => q;
  q.eq = (k, v) => { q.where[k] = v; return q; };
  q.in = (_k, ids) => { q.ids = ids; return q; };
  q.maybeSingle = () => { q.one = true; return run(); };
  q.then = (ok, no) => run().then(ok, no);
  return q;
});
vi.mock('../../lib/supabase', () => ({
  supabase: { from, rpc: async (fn) => { srv.trace.push(fn); return { data: [], error: null }; } },
  restRpc: async (fn, p) => { srv.sent.push([fn, structuredClone(p)]); return { data: null, error: null }; },
  restInsert: async () => ({}), restUpdate: async () => ({}),
}));
vi.mock('../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' }, isOwner: true }) }));
vi.mock('../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({
    currentTenantId: 'T1', currentTenant: { id: 'T1', plan: 'PRO' }, businessType: 'RETAIL', isModuleOn: () => false,
    businessProfile: { tax_mode: 'EXCLUSIVE', state: 'Kerala', currencySymbol: '₹' },
  }),
}));
vi.mock('../../hooks/useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));
vi.mock('../../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../../hooks/useInventory', () => ({
  useInventory: () => ({ products: [{ id: 'p', name: 'Rice', stock: 1e6, price: 100, taxRate: 18, unit: 'PCS' }], inventoryBalances: [], inventoryLocations: [], loading: false, refetch: () => {}, refreshStock: async () => ({ ok: true }) }),
}));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../hooks/useTables', () => ({ useTables: () => ({ tables: [], openTabs: [] }) }));
vi.mock('../../hooks/useKOT', () => ({ useKOT: () => ({}) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({ setStatus: async () => ({}) }) }));
vi.mock('../../hooks/useOrders', () => ({ useOrders: () => ({}) }));
vi.mock('../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('../../components/TopBarSlot', () => ({ default: () => null }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: () => null }));
vi.mock('./components/CashBillPrint', () => ({ default: () => null }));
globalThis.React = React;

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
let dom; let root; let act;
const turn = (ms = 4) => act(async () => { await new Promise((r) => { setTimeout(r, ms); }); });
const key = (k) => act(async () => { window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false }); });
const isOpen = () => walk(dom.container, (n) => /Search/i.test(n.getAttribute?.('placeholder') || '')).length > 0;

/** Opens New sale; returns what was asked of the server before the register was there. */
async function open({ first, clientId, items = true, copy = [], lists = { clients: [ASHA] }, down = false, one = null }) {
  Object.assign(srv, { first, lists, one, trace: [], sent: [], down });
  localStorage.setItem('sm.localFirst', first === 'device' ? 'on' : 'off');
  (await import('../../lib/offline/mode.js')).configureLocalFirst('T1');
  if (copy.length) await (await import('../../lib/offline/cache.js')).putRecords('clients', copy);
  if (items) sessionStorage.setItem('estimate_cart', JSON.stringify({ estimateId: 'E1', clientId, items: [{ id: 'p', name: 'Rice', rate: 100, qty: 1, taxRate: 18 }] }));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: SalesPage } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><SalesPage /></MemoryRouter>); });
  for (let i = 0; i < 1500 && !isOpen(); i += 1) await turn();
  const before = [...srv.trace];
  await turn(60);
  return { before, asked: [...srv.trace] };
}
/** Takes the bill's money; returns the sale as it left, from the server call or the device's queue. */
async function sell() {
  const queued = async () => (await (await import('../../lib/offline/outbox.js')).allOps()).filter((o) => o.table === 'process_sale').map((o) => o.payload);
  await key('F10'); await turn(20); await key('Enter');
  for (let i = 0; i < 300; i += 1) {
    await turn();
    const direct = srv.sent.filter(([fn]) => fn === 'process_sale').map(([, p]) => p);
    const all = srv.first === 'device' ? await queued() : direct;
    if (all.length) { const { p_id: id, p_date: date, ...rest } = all[0]; expect([id, date]).toEqual([expect.stringMatching(/^SAL-/), expect.any(String)]); return rest; }
  }
  throw new Error(`no sale left: ${JSON.stringify(srv.sent)} ${console.error.mock.calls.map((c) => c.map(String).join(' ')).join(' / ')} ${dom.container.textContent.slice(0, 600)}`);
}
beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => {
  await act(async () => root.unmount());
  const o = await import('../../lib/offline/outbox.js'); await o.clearOps();
  await emptyDevice(); dom.cleanup(); vi.restoreAllMocks();
});

describe.each(['server', 'device'])('%s first', (first) => {
  const copy = first === 'device' ? [ASHA] : [];
  it('a plain new bill: the same requests, in the same order, before and after the register opens', async () => {
    expect(await open({ first, items: false, copy })).toMatchSnapshot();
  });
  it('a client who is on the list: the same requests, and the same sale', async () => {
    expect(await open({ first, clientId: 'C1', copy })).toMatchSnapshot();
    expect(await sell()).toMatchSnapshot();
  });
  it('a client who is not on the list yet: the bill is theirs all the same', async () => {
    await open({ first, clientId: 'C1', lists: { clients: [] }, one: ASHA });
    expect((await sell()).p_shop_id).toBe('C1');
  }, 20000);
});

describe('device first, the server cannot be reached', () => {
  it('a client on the device: the bill is theirs, and nobody waits for the server', async () => {
    await open({ first: 'device', clientId: 'C1', copy: [ASHA], down: true });
    expect(srv.trace.filter((t) => t.startsWith('one of'))).toEqual([]);
    expect((await sell()).p_shop_id).toBe('C1');
  });
});
