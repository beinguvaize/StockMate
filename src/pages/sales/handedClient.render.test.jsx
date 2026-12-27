import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * An estimate or order opened in New sale: the bill is for its client, or the
 * person is told and chooses. The real sales page and register.
 */
const LIST = [{ id: 'C1', name: 'Asha Stores', state: 'Kerala', outstanding_balance: 0 }, { id: 'C2', name: 'Other', outstanding_balance: 0 }];
const shop = vi.hoisted(() => ({}));
// Any read of `clients` the page itself makes; the lists come from the hooks.
const from = vi.hoisted(() => (table) => {
  const q = { table, where: {} };
  const answer = async () => {
    if (table !== 'clients') return { data: null, error: null };
    shop.reads.push(q.where);
    return shop.server();
  };
  for (const m of ['select', 'order', 'limit', 'range', 'in', 'or', 'gt', 'gte', 'lt', 'lte', 'neq', 'not', 'abortSignal']) q[m] = () => q;
  for (const m of ['eq', 'is']) q[m] = (k, v) => { q.where[k] = v; return q; };
  q.maybeSingle = answer; q.then = (ok, no) => answer().then(ok, no);
  return q;
});
vi.mock('../../lib/supabase', () => ({ supabase: { from, rpc: async () => ({ data: [], error: null }) }, restRpc: async () => ({ data: null, error: null }), restInsert: async () => ({}), restUpdate: async () => ({}) }));
vi.mock('../../lib/offline/cache', async (orig) => ({ ...(await orig()), getRecords: (t) => { shop.copyReads.push(t); return shop.copy(); } }));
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
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({
    sales: [], clients: shop.clients, invoices: [], salesReturns: [], loading: shop.loading, refetch: () => {},
    placeSale: async (s) => { shop.sales.push(s); return { success: true, id: s.id }; },
    createInvoice: async () => ({ success: true }), updateInvoiceDelivery: async () => ({}),
  }),
}));
vi.mock('../../hooks/useInventory', () => ({
  useInventory: () => ({ products: [{ id: 'p', name: 'Rice', stock: 1e6, price: 100, taxRate: 18, unit: 'PCS' }], inventoryBalances: [], inventoryLocations: [], loading: false, refetch: () => {}, refreshStock: async () => ({ ok: true }) }),
}));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../hooks/useTables', () => ({ useTables: () => ({ tables: [], openTabs: [] }) }));
vi.mock('../../hooks/useKOT', () => ({ useKOT: () => ({}) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({ setStatus: async (...a) => { shop.marked.push(a); return {}; } }) }));
vi.mock('../../hooks/useOrders', () => ({ useOrders: () => ({ advanceStatus: async (...a) => { shop.marked.push(a); return {}; } }) }));
vi.mock('../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('../../components/TopBarSlot', () => ({ default: () => null }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: () => null }));
vi.mock('./components/CashBillPrint', () => ({ default: () => null }));
globalThis.React = React;

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const ITEMS = [{ id: 'p', name: 'Rice', rate: 100, qty: 1, taxRate: 18 }];

let dom; let root; let act; let draw;
const wait = (ms = 15) => act(async () => { await new Promise((r) => { setTimeout(r, ms); }); });
const key = (k) => act(async () => { window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false }); });
const text = () => dom.container.textContent;
const button = (name) => walk(dom.container, (n) => n.tagName === 'BUTTON' && n.textContent.trim() === name)[0];
const press = async (name) => { await act(async () => { props(button(name)).onClick({}); }); await wait(); };
const register = () => walk(dom.container, (n) => /pos-search|item-search/.test(n.getAttribute?.('id') || '') || /Search/i.test(n.getAttribute?.('placeholder') || '')).length > 0;
const sell = async () => {
  await key('F10'); await wait(); await key('Enter');
  for (let i = 0; i < 200 && !shop.sales.length; i += 1) await wait(5);
  return shop.sales[0];
};
const offline = (off) => Object.defineProperty(globalThis.navigator, 'onLine', { configurable: true, get: () => !off });

async function open(handed) {
  if (handed) sessionStorage.setItem('estimate_cart', JSON.stringify({ items: ITEMS, ...handed }));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: SalesPage } = await import('./index.jsx');
  root = createRoot(dom.container);
  draw = () => act(async () => { root.render(<MemoryRouter><SalesPage /></MemoryRouter>); });
  await draw();
}
beforeEach(async () => {
  Object.assign(shop, { clients: [], loading: false, reads: [], copyReads: [], sales: [], marked: [], copy: async () => [], server: async () => ({ data: null, error: null }) });
  dom = installMiniDom();
  ({ act } = await import('react'));
  offline(false);
  vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); offline(false); dom.cleanup(); vi.restoreAllMocks(); });

const EST = { estimateId: 'E1', clientId: 'C1' };

describe('as today', () => {
  it('a plain new bill: the register at once, nothing looked up', async () => {
    shop.clients = LIST;
    await open(null);
    expect(register()).toBe(true);
    await wait(50);
    expect([shop.reads, shop.copyReads]).toEqual([[], []]);
  });
  it('no client on the estimate: the register at once, Walk-in, nothing looked up', async () => {
    await open({ estimateId: 'E1', clientId: null });
    expect(register()).toBe(true);
    expect((await sell()).clientId).toBe('WALKIN');
    expect([shop.reads, shop.copyReads]).toEqual([[], []]);
  });
  it('the client is on the list: the register at once, nothing looked up, the same sale', async () => {
    shop.clients = LIST;
    await open(EST);
    expect(register()).toBe(true);
    const { id, ...sale } = await sell();
    expect(id).toMatch(/^SAL-/);
    expect(sale).toMatchSnapshot();
    expect([shop.reads, shop.copyReads]).toEqual([[], []]);
    expect(shop.marked).toEqual([['E1', 'CONVERTED', { converted_sale_id: id }]]);
  });
  it('while the page is loading its lists, nothing else is asked', async () => {
    shop.loading = true;
    await open(EST);
    await wait(50);
    expect([register(), shop.reads, shop.copyReads]).toEqual([false, [], []]);
    Object.assign(shop, { loading: false, clients: LIST });
    await draw();
    expect(register()).toBe(true);
    expect([shop.reads, shop.copyReads]).toEqual([[], []]);
  });
});

describe('the client is not on the list when the bill would open', () => {
  it('on this device\'s copy: the bill is theirs, the server is not asked', async () => {
    shop.copy = async () => LIST;
    offline(true);
    await open(EST); await wait();
    expect((await sell()).clientId).toBe('C1');
    expect(shop.reads).toEqual([]);
  });
  it.each([['estimate', EST, ['E1', 'CONVERTED']], ['order', { orderId: 'O1', clientId: 'C1' }, ['O1', 'INVOICED']]])('online, from an %s: one read of that one client, and the bill is theirs', async (_n, handed, marked) => {
    shop.server = async () => ({ data: LIST[0], error: null });
    await open(handed); await wait();
    expect(text()).toContain('Asha Stores');
    expect((await sell()).clientId).toBe('C1');
    expect(shop.reads).toEqual([{ tenant_id: 'T1', id: 'C1', deleted_at: null }]);
    expect(shop.marked[0].slice(0, 2)).toEqual(marked);
  });
  it('offline with no copy: the choice is there at once and nothing is asked', async () => {
    offline(true);
    await open(EST); await wait();
    expect(text()).toMatch(/client of this estimate could not be found/);
    expect(text()).toMatch(/offline/);
    expect([register(), shop.reads]).toEqual([false, []]);
    await press('Walk-in');
    expect(register()).toBe(true);
    const sale = await sell();
    expect([sale.clientId, sale.items.length]).toEqual(['WALKIN', 1]);
    expect(shop.marked).toHaveLength(1);
  });
  it('the read fails: it says so, and Try again finds them', async () => {
    shop.server = async () => ({ data: null, error: { message: 'Failed to fetch' } });
    await open({ orderId: 'O1', clientId: 'C1' }); await wait();
    expect(text()).toMatch(/client of this order could not be found/);
    shop.server = async () => ({ data: LIST[0], error: null });
    await press('Try again');
    expect((await sell()).clientId).toBe('C1');
  });
  it('the server never answers, nor the device copy: the choice comes all the same', async () => {
    shop.copy = () => new Promise(() => {});
    shop.server = () => new Promise(() => {});
    await open(EST); await wait(500);
    expect(text()).toMatch(/Finding the client of this estimate/);
    await wait(3800);
    expect(button('Walk-in')).toBeTruthy();
    await press('Walk-in');
    expect(register()).toBe(true);
  }, 15000);
  it('removed from the list: it says that', async () => {
    await open(EST); await wait();
    expect(text()).toMatch(/not on your client list/);
  });
  it('the list arrives while the choice is shown: the bill opens for them', async () => {
    shop.server = async () => ({ data: null, error: { message: 'Failed to fetch' } });
    await open(EST); await wait();
    shop.clients = LIST;
    await draw(); await wait();
    expect((await sell()).clientId).toBe('C1');
  });
  it('once open, the bill stays open and theirs whatever the list does', async () => {
    shop.clients = LIST;
    await open(EST);
    shop.clients = [];
    await draw(); await wait();
    expect(register()).toBe(true);
    expect((await sell()).clientId).toBe('C1');
    expect(shop.reads).toEqual([]);
  });
  it('a delivery address the cashier cleared stays cleared when the page is drawn again', async () => {
    shop.server = async () => ({ data: { ...LIST[0], address: '12 Beach Road' }, error: null });
    await open(EST); await wait();
    await key('F10'); await wait(); await press('Delivery');
    const address = () => walk(dom.container, (n) => props(n)?.value !== undefined && /address/i.test(`${props(n).placeholder} ${props(n)['aria-label']} ${props(n).id}`))[0];
    expect(props(address()).value).toBe('12 Beach Road');
    await act(async () => { props(address()).onChange({ target: { value: '' } }); }); await wait();
    await draw(); await wait();
    expect(props(address()).value).toBe('');
  });
});

describe('the items handed over, while the page is still opening', () => {
  const stash = () => sessionStorage.getItem('estimate_cart');
  const mount = async (tree) => {
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    await act(async () => { root.render(tree); });
  };
  const page = async () => {
    const { MemoryRouter } = await import('react-router-dom');
    const { default: SalesPage } = await import('./index.jsx');
    return { MemoryRouter, SalesPage };
  };
  const hand = () => sessionStorage.setItem('estimate_cart', JSON.stringify({ items: ITEMS, ...EST }));
  /** Again from nothing, as a reload does: no goodbye from the page that was there. */
  const reload = async () => {
    const { MemoryRouter, SalesPage } = await page();
    const old = root; await mount(<MemoryRouter><SalesPage /></MemoryRouter>);
    return () => act(async () => old.unmount());
  };

  it('the first drawing is thrown away: the items are there in the next one', async () => {
    shop.clients = LIST; hand();
    const { MemoryRouter, SalesPage } = await page();
    let there; const part = new Promise((ok) => { there = ok; }); let ready = false;
    part.then(() => { ready = true; });
    // Drawn after the page, and not there yet: React drops the whole drawing and starts anew.
    const Late = () => { if (!ready) throw part; return null; };
    await mount(<MemoryRouter><React.Suspense fallback="wait"><SalesPage /><Late /></React.Suspense></MemoryRouter>);
    expect(register()).toBe(false);
    await act(async () => { there(); await part; }); await wait();
    const sale = await sell();
    expect([sale.clientId, sale.items.map((i) => [i.productId ?? i.id, i.quantity])]).toEqual(['C1', [['p', 1]]]);
  });

  it('reloaded while the lists were loading: the items are still there', async () => {
    shop.loading = true; await open(EST);
    Object.assign(shop, { loading: false, clients: LIST });
    const gone = await reload();
    const sale = await sell();
    expect([sale.clientId, sale.items.length]).toEqual(['C1', 1]);
    await gone();
  });

  it('once the bill is open they are used up: opened again, or reloaded, it is a plain new bill', async () => {
    shop.clients = LIST; await open(EST);
    expect(stash()).toBe(null);
    await act(async () => root.unmount());
    await open(null);
    expect(text()).not.toContain('Asha Stores');
    await key('F10'); await wait(); await key('Enter'); await wait(60);
    expect(shop.sales).toEqual([]);
  });

  it('left while the lists were loading: nothing waits for the next New sale', async () => {
    shop.loading = true; await open(EST);
    await act(async () => root.unmount());
    expect(stash()).toBe(null);
    await open(null);
  });

  it('newer items put there meanwhile are not taken away', async () => {
    shop.loading = true; await open(EST);
    sessionStorage.setItem('estimate_cart', 'newer');
    Object.assign(shop, { loading: false, clients: LIST }); await draw();
    expect(stash()).toBe('newer');
  });

  it('drawn twice, as in development: the items are on the bill once', async () => {
    shop.clients = LIST; hand();
    const { MemoryRouter, SalesPage } = await page();
    await mount(<React.StrictMode><MemoryRouter><SalesPage /></MemoryRouter></React.StrictMode>); await wait();
    const sale = await sell();
    expect(sale.items).toHaveLength(1);
    expect(shop.sales).toHaveLength(1);
    expect(stash()).toBe(null);
  });
});
