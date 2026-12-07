import { describe, it, expect, vi, beforeEach } from 'vitest';
import { createTableStore, FRESH_MS, DAILY_MS } from './tableStore.js';
import { createProbeBatcher, decide, tombstoneIds } from './syncProbe.js';
import { holdGate, CLIENT_PAYMENT_PEOPLE_KEYS, clientPaymentSalesKeys } from './moneyGate.js';

/**
 * The shared per-shop read store (lib/tableStore.js) against fakes: a fake
 * clock, write counter, device copy, probe and server.
 */

const T = 'shop-a';
const U = 'user-1';
const flush = async (n = 6) => { for (let i = 0; i < n; i++) await new Promise((r) => setTimeout(r, 0)); };

function fakeDevice() {
  const lists = new Map(); const metas = new Map();
  const calls = [];
  return {
    lists, metas, calls,
    getList: async (u, t, k) => lists.get(`${u}|${t}|${k}`) ?? null,
    putList: async (u, t, k, v) => { calls.push(['put', k]); lists.set(`${u}|${t}|${k}`, structuredClone(v)); },
    deleteList: async (u, t, k) => { lists.delete(`${u}|${t}|${k}`); },
    getMeta: async (u, t) => metas.get(`${u}|${t}`) ?? null,
    putMeta: async (u, t, v) => { metas.set(`${u}|${t}`, v); },
    clearShop: async (u, t) => { calls.push(['clearShop', t]); for (const k of [...lists.keys()]) if (k.startsWith(`${u}|${t}|`)) lists.delete(k); },
    clearAll: async () => { calls.push(['clearAll']); lists.clear(); metas.clear(); },
  };
}

function setup({ device = fakeDevice(), probe = null } = {}) {
  let clock = 1_000_000;
  let epoch = 0;
  const store = createTableStore({
    device, deviceOn: () => true, epoch: () => epoch, probe,
    now: () => clock, setTimer: (fn) => setTimeout(fn, 0),
  });
  store.setScope({ userId: U, tenantId: T });
  return {
    store, device,
    tick: (ms) => { clock += ms; },
    write: () => { epoch += 1; },
    get clock() { return clock; },
  };
}

const rows = (...ids) => ids.map((id, i) => ({ id, tenant_id: T, name: `N${id}`, updated_at: new Date(Date.UTC(2026, 10, 1, 10, i)).toISOString() }));
const server = (data) => {
  const f = vi.fn(async () => ({ data: typeof data === 'function' ? data() : data, error: null }));
  return f;
};

describe('shared store reuse', () => {
  it('a second screen opening gets the rows with no request at all', async () => {
    const { store } = setup();
    const fetch = server(rows('a', 'b'));
    const first = await store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    const second = await store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    expect(first.map((r) => r.id)).toEqual(['a', 'b']);
    expect(second).toBe(first);
    expect(fetch).toHaveBeenCalledTimes(1);   // 0 blocking requests on the second mount
    expect(store.freshness(T, ['products']).savedCopy).toBe(false);
  });

  it('a forced read (after a save, Refresh) always goes to the server', async () => {
    const { store } = setup();
    const fetch = server(rows('a'));
    await store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    await store.read('products', { table: 'products', tenantId: T, fetch });
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('after any write from this tab, the next screen waits for the server', async () => {
    const env = setup();
    const fetch = server(rows('a'));
    await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    env.write();
    await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    expect(fetch).toHaveBeenCalledTimes(2);
    expect(env.store.freshness(T, ['products']).savedCopy).toBe(false);
  });
});

describe('stale flag lifecycle and the money hold', () => {
  it('older rows are shown as a saved copy, held, then confirmed', async () => {
    const env = setup();
    let gate;
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockImplementationOnce(() => new Promise((r) => { gate = r; }));
    const owner = {};
    const got = [];
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: (r) => got.push(r) });
    env.tick(FRESH_MS + 1);
    const shown = await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: (r) => got.push(r) });
    expect(shown.map((r) => r.id)).toEqual(['a']);           // at once, from memory
    let f = env.store.freshness(T, ['clients']);
    expect(f).toMatchObject({ savedCopy: true, updating: true, error: null });
    expect(holdGate(f).held).toBe(true);                     // money actions wait
    gate({ data: rows('a', 'b'), error: null });
    await flush();
    f = env.store.freshness(T, ['clients']);
    expect(f).toMatchObject({ savedCopy: false, updating: false });
    expect(holdGate(f).held).toBe(false);
    expect(got.at(-1).map((r) => r.id)).toEqual(['a', 'b']);   // the screen got the fresh rows
    expect(env.store.status().change).toMatchObject({ key: 'clients', count: 1 });
  });

  it('a failed refresh shows the server reason, keeps the copy, never blanks it, and stays held', async () => {
    const env = setup();
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockResolvedValue({ data: null, error: { message: 'JWT expired' } });
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true });
    env.tick(FRESH_MS + 1);
    const shown = await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true });
    await flush();
    expect(shown.length).toBe(1);
    const f = env.store.freshness(T, ['clients']);
    expect(f).toMatchObject({ savedCopy: true, updating: false, error: 'JWT expired' });
    expect(holdGate(f)).toMatchObject({ held: true, failed: true });
    expect(env.store.status().state).toBe('stale');
    // Try again: a full read in the background, and the hold lifts when it lands.
    fetch.mockResolvedValueOnce({ data: rows('a'), error: null });
    await env.store.retry(T, ['clients']);
    expect(env.store.freshness(T, ['clients'])).toMatchObject({ savedCopy: false, error: null });
    expect(env.store.status().state).toBe('ok');
  });
});

describe('device copy, shop switch, sign-out, online-only', () => {
  it('a cold start shows the device copy as a saved copy, then confirms it', async () => {
    const device = fakeDevice();
    device.lists.set(`${U}|${T}|products`, { rows: rows('x'), watermark: null, lastFull: 1, savedAt: 5 });
    const env = setup({ device });
    const fetch = server(rows('x', 'y'));
    const got = await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true });
    expect(got.map((r) => r.id)).toEqual(['x']);
    expect(env.store.freshness(T, ['products'])).toMatchObject({ savedCopy: true, savedAt: 5 });
    await flush();
    expect(env.store.entry('products').rows.map((r) => r.id)).toEqual(['x', 'y']);
    expect(env.store.freshness(T, ['products']).savedCopy).toBe(false);
  });

  it('a shop switch never hands out the other shop\'s rows, from memory or the device', async () => {
    const env = setup();
    await env.store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a-1')), reuse: true });
    env.store.setScope({ userId: U, tenantId: 'shop-b' });
    expect(env.store.entry('products')).toBeNull();                 // memory dropped at once
    const forB = server([{ id: 'b-1', tenant_id: 'shop-b' }]);
    const b = await env.store.read('products', { table: 'products', tenantId: 'shop-b', fetch: forB, reuse: true });
    expect(b.map((r) => r.id)).toEqual(['b-1']);                   // shop A's device copy is keyed apart
    // A late read for the old shop is passed through and stored nowhere.
    const lateA = await env.store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a-2')), reuse: true });
    expect(lateA.map((r) => r.id)).toEqual(['a-2']);
    expect(env.store.entry('products').rows.map((r) => r.id)).toEqual(['b-1']);
  });

  it('a read that finishes after the shop switched is never stored', async () => {
    const env = setup();
    let land;
    const slow = vi.fn(() => new Promise((r) => { land = r; }));
    const p = env.store.read('products', { table: 'products', tenantId: T, fetch: slow, reuse: true });
    await flush(2);
    env.store.setScope({ userId: U, tenantId: 'shop-b' });
    land({ data: rows('a-1'), error: null });
    await p;
    expect(env.store.entry('products')).toBeNull();
    expect([...env.device.lists.keys()].some((k) => k.includes('|shop-b|'))).toBe(false);
  });

  it('sign-out drops memory and every saved copy on the device', async () => {
    const env = setup();
    await env.store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a')), reuse: true });
    await flush();
    expect(env.device.lists.size).toBe(1);
    await env.store.clearAll();
    expect(env.device.lists.size).toBe(0);
    expect(env.store.scope).toEqual({ userId: null, tenantId: null });
    expect(env.store.handles(T, 'products')).toBe(false);
  });

  it('online-only tables (tiers.js) are never reused and never saved on the device', async () => {
    const env = setup();
    expect(env.store.handles(T, 'account_transactions')).toBe(false);
    expect(env.store.handles(T, 'payroll')).toBe(false);
    const fetch = server([{ id: 'x', tenant_id: T }]);
    await env.store.read('account_transactions', { table: 'account_transactions', tenantId: T, fetch, reuse: true });
    await env.store.read('account_transactions', { table: 'account_transactions', tenantId: T, fetch, reuse: true });
    await flush();
    expect(fetch).toHaveBeenCalledTimes(2);
    expect(env.store.entry('account_transactions')).toBeNull();
    expect(env.device.calls.filter(([, k]) => k === 'account_transactions')).toEqual([]);
  });
});

/** A supabase-ish client that answers `updated_at > since` reads from a list. */
function changedClient(table, data) {
  const asked = [];
  const chain = { _f: {} };
  chain.select = () => chain;
  chain.eq = () => chain;
  chain.gt = (col, v) => { chain._f.since = v; return chain; };
  chain.order = () => chain;
  chain.range = async () => {
    asked.push(chain._f.since);
    return { data: data.filter((r) => Date.parse(r.updated_at) > Date.parse(chain._f.since)), error: null };
  };
  return { asked, from: (t) => { expect(t).toBe(table); return chain; } };
}

describe('changes-only reads through the probe', () => {
  const answer = (t) => ({ now: '2026-11-02T00:00:00Z', restored_at: null, t });

  it('merges changed rows and applies deletions, with one probe for every list', async () => {
    const call = vi.fn(async (tenantId, since) => {
      expect(tenantId).toBe(T);
      expect(Object.keys(since).sort()).toEqual(['w.inventory_balances', 'w.products']);
      return answer({
        'w.products': { c: 2, m: '2026-11-01T12:00:00Z' },
        'w.inventory_balances': { c: 0, m: null, d: [['bal-2', '2026-11-01T11:00:00Z']], dx: false },
      });
    });
    const probe = createProbeBatcher({ call });
    const env = setup({ probe });
    const prodClient = changedClient('products', [
      { id: 'a', tenant_id: T, name: 'A2', updated_at: '2026-11-01T12:00:00Z' },
      { id: 'b', tenant_id: T, name: 'Nb', deleted_at: '2026-11-01T11:30:00Z', updated_at: '2026-11-01T11:30:00Z' },
    ]);
    const keepAlive = (r) => !r.deleted_at;
    await env.store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a', 'b', 'c')), reuse: true,
      delta: { client: prodClient, keep: keepAlive, compare: (x, y) => x.name.localeCompare(y.name) } });
    await env.store.read('inventory_balances', { table: 'inventory_balances', tenantId: T,
      fetch: server(rows('bal-1', 'bal-2')), reuse: true, delta: { client: prodClient } });
    await env.store.learnRestore(null);   // baseline: no restore
    env.tick(FRESH_MS + 1);
    await env.store.refresh(T, ['products', 'inventory_balances']);
    await flush();
    expect(call).toHaveBeenCalledTimes(1);                  // one probe for both lists
    expect(prodClient.asked).toHaveLength(1);              // only products moved
    expect(env.store.entry('products').rows.map((r) => `${r.id}:${r.name}`)).toEqual(['a:A2', 'c:Nc']);
    expect(env.store.entry('inventory_balances').rows.map((r) => r.id)).toEqual(['bal-1']);
    expect(env.store.freshness(T, ['products', 'inventory_balances']).savedCopy).toBe(false);
  });

  it('a restored shop drops the saved copy and reads every list again', async () => {
    const call = vi.fn(async () => answer({ 'w.products': { c: 0, m: null } }));
    const probe = createProbeBatcher({ call });
    const env = setup({ probe });
    const fetch = server(rows('a'));
    await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true, delta: { client: changedClient('products', []) } });
    await env.store.learnRestore('2026-10-01T00:00:00Z');  // what this device knew
    call.mockResolvedValueOnce({ ...answer({ 'w.products': { c: 0 } }), restored_at: '2026-11-01T09:00:00Z' });
    env.tick(FRESH_MS + 1);
    await env.store.refresh(T, ['products']);
    await flush();
    expect(env.device.calls).toContainEqual(['clearShop', T]);
    expect(fetch).toHaveBeenCalledTimes(2);                // full read after the restore
    expect(env.store.freshness(T, ['products']).savedCopy).toBe(false);
  });

  it('a probe failure falls back to a full read, never leaving the copy marked current', async () => {
    const probe = createProbeBatcher({ call: vi.fn(async () => { throw new Error('probe down'); }) });
    const env = setup({ probe });
    let land;
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockImplementationOnce(() => new Promise((r) => { land = r; }));
    await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true, delta: { client: changedClient('products', []) } });
    await env.store.learnRestore(null);
    env.tick(FRESH_MS + 1);
    env.store.refresh(T, ['products']);
    await flush();
    expect(fetch).toHaveBeenCalledTimes(2);                // the full read
    expect(env.store.freshness(T, ['products'])).toMatchObject({ savedCopy: true, updating: true });
    land({ data: rows('a', 'b'), error: null });
    await flush();
    expect(env.store.freshness(T, ['products']).savedCopy).toBe(false);
    expect(env.store.entry('products').rows).toHaveLength(2);
  });

  it('reads the list whole once a day, whatever the probe would say', async () => {
    const call = vi.fn(async () => answer({ 'w.products': { c: 0 } }));
    const env = setup({ probe: createProbeBatcher({ call }) });
    const fetch = server(rows('a'));
    await env.store.read('products', { table: 'products', tenantId: T, fetch, reuse: true, delta: { client: changedClient('products', []) } });
    env.tick(DAILY_MS + 1);
    await env.store.refresh(T, ['products']);
    await flush();
    expect(call).not.toHaveBeenCalled();
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('decide: capped counts, too many deletions and missing answers mean a full read', () => {
    expect(decide(undefined, 'products').kind).toBe('full');
    expect(decide({ c: 1000 }, 'products').kind).toBe('full');
    expect(decide({ c: 0, dx: true, d: [] }, 'inventory_balances').kind).toBe('full');
    expect(decide({ c: 3 }, 'products').kind).toBe('rows');
    expect(decide({ c: 0, d: [['x', 't']] }, 'users')).toMatchObject({ kind: 'none', tombstones: [['x', 't']] });
  });

  it('a tombstone never removes a row written again after the delete', () => {
    const held = [{ id: 'a', updated_at: '2026-11-01T12:00:00Z' }, { id: 'b', updated_at: '2026-11-01T09:00:00Z' }];
    expect(tombstoneIds(held, [['a', '2026-11-01T10:00:00Z'], ['b', '2026-11-01T10:00:00Z']])).toEqual(['b']);
  });
});

beforeEach(() => { vi.restoreAllMocks(); });

describe('client payment hold (Client Account ⋮ menu)', () => {
  it('a background re-check that fails once retries by itself and lifts the hold, no Try again', async () => {
    const env = setup();
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockResolvedValueOnce({ data: null, error: { message: 'Failed to fetch' } })
      .mockResolvedValueOnce({ data: rows('a', 'b'), error: null });
    const owner = {};
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    env.tick(FRESH_MS + 1);
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    await flush(12);
    expect(fetch).toHaveBeenCalledTimes(3);
    const f = env.store.freshness(T, ['clients']);
    expect(f).toMatchObject({ savedCopy: false, error: null });
    expect(holdGate(f).held).toBe(false);
  });

  it('after the quick retry fails too, one later try still un-sticks it while the screen is open', async () => {
    const env = setup();
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockResolvedValueOnce({ data: null, error: { message: 'Failed to fetch' } })
      .mockResolvedValueOnce({ data: null, error: { message: 'Failed to fetch' } })
      .mockResolvedValueOnce({ data: rows('a'), error: null });
    const owner = {};
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    env.tick(FRESH_MS + 1);
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    await flush(20);
    expect(fetch).toHaveBeenCalledTimes(4);
    expect(holdGate(env.store.freshness(T, ['clients'])).held).toBe(false);
  });

  it('the later try is a single attempt: a list that stays down stops asking', async () => {
    const env = setup();
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockResolvedValue({ data: null, error: { message: 'Failed to fetch' } });
    const owner = {};
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    env.tick(FRESH_MS + 1);
    await env.store.read('clients', { table: 'clients', tenantId: T, fetch, reuse: true, owner, onRefresh: () => {} });
    await flush(30);
    expect(fetch).toHaveBeenCalledTimes(4);           // first read, re-check, quick retry, later try
    expect(holdGate(env.store.freshness(T, ['clients']))).toMatchObject({ held: true, failed: true });
  });

  it('a failed users / employees / returns list does not hold a client payment', async () => {
    const env = setup();
    const ok = server(rows('a'));
    const down = {};
    for (const k of ['users', 'employees', 'sales_returns']) {
      down[k] = vi.fn()
        .mockResolvedValueOnce({ data: rows(`${k}-1`), error: null })
        .mockResolvedValue({ data: null, error: { message: 'JWT expired' } });
    }
    for (const k of ['clients', 'invoices', 'sales:nested']) await env.store.read(k, { table: k.split(':')[0], tenantId: T, fetch: ok, reuse: true });
    for (const k of Object.keys(down)) await env.store.read(k, { table: k, tenantId: T, fetch: down[k], reuse: true });
    env.tick(FRESH_MS + 1);
    for (const k of Object.keys(down)) await env.store.read(k, { table: k, tenantId: T, fetch: down[k], reuse: true });
    await flush(20);
    for (const k of Object.keys(down)) expect(holdGate(env.store.freshness(T, [k]))).toMatchObject({ held: true, failed: true });
    // Before: the page held on every people list and every sales-area list.
    expect(holdGate(env.store.freshness(T, ['clients', 'employees', 'users'])).held).toBe(true);
    // Now: only what a payment starts from.
    const hold = holdGate(
      env.store.freshness(T, CLIENT_PAYMENT_PEOPLE_KEYS),
      env.store.freshness(T, clientPaymentSalesKeys('sales:nested')),
    );
    expect(hold.held).toBe(false);
    expect(clientPaymentSalesKeys('sales:lean')).toEqual(['sales:lean', 'clients', 'invoices']);
  });

  it('a failed clients, sales or invoices list still holds it', async () => {
    const env = setup();
    const fetch = vi.fn()
      .mockResolvedValueOnce({ data: rows('a'), error: null })
      .mockResolvedValue({ data: null, error: { message: 'JWT expired' } });
    await env.store.read('invoices', { table: 'invoices', tenantId: T, fetch, reuse: true });
    env.tick(FRESH_MS + 1);
    await env.store.read('invoices', { table: 'invoices', tenantId: T, fetch, reuse: true });
    await flush(20);
    expect(holdGate(env.store.freshness(T, clientPaymentSalesKeys('sales:nested'))).held).toBe(true);
  });
});

describe('"Refresh now" and "Last updated" (web top-bar menu)', () => {
  const owner = () => ({});
  it('re-reads every list a screen is showing, from the server, and hands the rows to the screens', async () => {
    const { store, tick } = setup();
    const a = owner(); const gotA = vi.fn();
    const products = server(rows('p1'));
    const clients = server(rows('c1'));
    const offScreen = server(rows('x'));
    await store.read('products', { table: 'products', tenantId: T, fetch: products, reuse: true, owner: a, onRefresh: gotA });
    await store.read('clients', { table: 'clients', tenantId: T, fetch: clients, reuse: true, owner: a, onRefresh: () => {} });
    const gone = owner();
    await store.read('suppliers', { table: 'suppliers', tenantId: T, fetch: offScreen, reuse: true, owner: gone, onRefresh: () => {} });
    store.releaseOwner(gone);   // that screen closed
    tick(5_000);
    const res = await store.reloadOnScreen();
    expect(res).toEqual({ ok: true, error: null, count: 2 });
    expect(products).toHaveBeenCalledTimes(2);   // read again although well inside FRESH_MS
    expect(clients).toHaveBeenCalledTimes(2);
    expect(offScreen).toHaveBeenCalledTimes(1);  // not on screen: not read
    expect(gotA).toHaveBeenCalledTimes(1);
  });

  it('a failed re-read hands back the server reason and turns the status to not up to date', async () => {
    const { store } = setup();
    let fail = false;
    const fetch = vi.fn(async () => (fail ? { data: null, error: { message: 'Failed to fetch' } } : { data: rows('a'), error: null }));
    await store.read('products', { table: 'products', tenantId: T, fetch, reuse: true, owner: owner(), onRefresh: () => {} });
    fail = true;
    const res = await store.reloadOnScreen();
    expect(res.ok).toBe(false);
    expect(res.error).toBe('Failed to fetch');
    expect(store.status().state).toBe('stale');
    expect(store.status().error).toBe('Failed to fetch');
    expect(store.entry('products').rows.map((r) => r.id)).toEqual(['a']);   // the copy stays on screen
  });

  it('Last updated is the oldest successful read on screen, and moves when a refresh lands', async () => {
    const { store, tick } = setup();
    const o = owner();
    expect(store.status().readAt).toBeNull();   // nothing on screen: say nothing
    const t0 = setup().clock;
    await store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a')), reuse: true, owner: o, onRefresh: () => {} });
    tick(60_000);
    await store.read('clients', { table: 'clients', tenantId: T, fetch: server(rows('c')), reuse: true, owner: o, onRefresh: () => {} });
    expect(store.status().readAt).toBe(t0);        // the older of the two
    tick(30_000);
    await store.reloadOnScreen();
    expect(store.status().readAt).toBe(t0 + 90_000);
  });

  it('Last updated is unknown (null) while any list on screen has never been read', async () => {
    const { store } = setup();
    const o = owner();
    await store.read('products', { table: 'products', tenantId: T, fetch: server(rows('a')), reuse: true, owner: o, onRefresh: () => {} });
    const never = vi.fn(() => new Promise(() => {}));   // first read still in flight
    store.read('clients', { table: 'clients', tenantId: T, fetch: never, reuse: true, owner: o, onRefresh: () => {} });
    await flush();
    expect(store.status().readAt).toBeNull();
  });

  it('a failed refresh does not move Last updated', async () => {
    const { store, tick } = setup();
    const t0 = setup().clock;
    let fail = false;
    const fetch = vi.fn(async () => (fail ? { data: null, error: { message: 'boom' } } : { data: rows('a'), error: null }));
    await store.read('products', { table: 'products', tenantId: T, fetch, reuse: true, owner: owner(), onRefresh: () => {} });
    tick(120_000);
    fail = true;
    await store.reloadOnScreen();
    expect(store.status().readAt).toBe(t0);
  });
});
