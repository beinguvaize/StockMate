import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import 'fake-indexeddb/auto';
import {
  handleShopSignIn, shopSwitchNotice, signOutPlan, confirmSignOut, itemsPhrase,
} from './shopSwitch.js';

/**
 * Shop switch: unsent work is never deleted by a sign-in.
 * ==========================================================================
 *
 * A different shop signing in on the same computer used to wipe the outbox,
 * deleting the previous shop's unsent bills with no word. Now each op carries
 * its shop, a switch keeps the other shop's ops, and the sync engine sends
 * only the signed-in shop's ops.
 */

const DB_NAME = 'stockmate-offline';
let handles = [];

const wipe = () => new Promise((resolve) => {
  const req = indexedDB.deleteDatabase(DB_NAME);
  req.onsuccess = req.onerror = req.onblocked = () => resolve();
});

const sentRpcs = [];

/** Real outbox + cache + sync engine over fake-indexeddb, network stubbed. */
const load = async () => {
  vi.resetModules();
  vi.doUnmock('./db.js');
  sentRpcs.length = 0;
  vi.doMock('../supabase.js', () => ({
    supabase: { from: () => ({ select: () => ({ gt: () => ({ order: () => ({ limit: async () => ({ data: [], error: null }) }) }) }) }) },
    restRpc: async (fn, payload) => { sentRpcs.push({ fn, payload }); return { data: null, error: null }; },
    restInsert: async (t, payload) => { sentRpcs.push({ fn: `insert ${t}`, payload }); return { error: null }; },
    restUpdate: async (t, payload) => { sentRpcs.push({ fn: `update ${t}`, payload }); return { error: null }; },
  }));
  const dbMod = await import('./db.js');
  dbMod.resetDbHandle();
  const h = await dbMod.getDb();
  if (h) handles.push(h);
  const outbox = await import('./outbox.js');
  const cache = await import('./cache.js');
  const sync = await import('./syncEngine.js');
  return { outbox, cache, sync, db: h };
};

const depsFrom = ({ outbox, cache }) => ({
  getMeta: cache.getMeta,
  setMeta: cache.setMeta,
  clearAll: cache.clearAll,
  readAllOpsStrict: outbox.readAllOpsStrict,
  adoptUntaggedOps: outbox.adoptUntaggedOps,
  setActiveOwner: outbox.setActiveOwner,
  opBelongsTo: outbox.opBelongsTo,
  isBillOp: outbox.isBillOp,
});

const sale = (id, tenant = undefined) => ({
  table: 'process_sale', type: 'rpc', payload: { p_id: id, ...(tenant ? { p_tenant_id: tenant } : {}) },
});

beforeEach(async () => {
  vi.stubGlobal('navigator', { onLine: true, userAgent: 'vitest' });
  await wipe();
});
afterEach(async () => {
  for (const h of handles) { try { h.close(); } catch (_) { /* closed */ } }
  handles = [];
  vi.unstubAllGlobals();
  vi.doUnmock('../supabase.js');
  vi.restoreAllMocks();
  await wipe();
});

describe('outbox entries carry their shop', () => {
  it('enqueue tags each op with the signed-in shop', async () => {
    const { outbox } = await load();
    outbox.setActiveOwner('shop-A');
    await outbox.enqueueAll([sale('s1'), { table: 'expenses', type: 'insert', payload: { id: 'e1' } }]);
    const all = await outbox.allOps();
    expect(all.map((o) => o.tenantId)).toEqual(['shop-A', 'shop-A']);
  });

  it('ownerKeyFor: tenant, else the user for an account with no tenant', async () => {
    const { outbox } = await load();
    expect(outbox.ownerKeyFor({ id: 'u1', tenant_id: 't1' })).toBe('t1');
    expect(outbox.ownerKeyFor({ id: 'u1' })).toBe('user:u1');
    expect(outbox.ownerKeyFor(null)).toBe(null);
  });

  it('outboxSummary counts this shop apart from kept ops of another shop', async () => {
    const { outbox } = await load();
    outbox.setActiveOwner('shop-A');
    await outbox.enqueueAll([sale('a1'), sale('a2'), { table: 'expenses', type: 'insert', payload: { id: 'e' } }]);
    outbox.setActiveOwner('shop-B');
    await outbox.enqueue(sale('b1'));
    const sum = await outbox.outboxSummary();
    expect(sum).toMatchObject({ total: 4, bills: 3, mine: 1, mineBills: 1, otherShop: 3, otherShopBills: 2 });
  });
});

describe('sync engine sends only the signed-in shop\'s ops', () => {
  it('a bill queued under shop A is never sent with shop B\'s session', async () => {
    const { outbox, sync } = await load();
    outbox.setActiveOwner('shop-A');
    await outbox.enqueue(sale('bill-A'));

    outbox.setActiveOwner('shop-B');
    const res = await sync.pushOutbox();

    expect(sentRpcs).toEqual([]);
    expect(res).toEqual({ sent: 0, skipped: 1 });
    const [op] = await outbox.allOps();
    // Skipped: not deleted, not failed, no attempt burned.
    expect(op.payload.p_id).toBe('bill-A');
    expect(op.status).toBeUndefined();
    expect(op.attempts).toBe(0);
  });

  it('the kept bill is sent when shop A signs in again', async () => {
    const { outbox, sync } = await load();
    outbox.setActiveOwner('shop-A');
    await outbox.enqueue(sale('bill-A'));
    outbox.setActiveOwner('shop-B');
    await outbox.enqueue(sale('bill-B'));

    await sync.pushOutbox();
    expect(sentRpcs.map((r) => r.payload.p_id)).toEqual(['bill-B']);

    outbox.setActiveOwner('shop-A');
    await sync.pushOutbox();
    expect(sentRpcs.map((r) => r.payload.p_id)).toEqual(['bill-B', 'bill-A']);
    expect(await outbox.allOps()).toEqual([]);
  });

  it('nobody signed in: nothing is sent', async () => {
    const { outbox, sync } = await load();
    outbox.setActiveOwner('shop-A');
    await outbox.enqueue(sale('bill-A'));
    outbox.setActiveOwner(null);
    await sync.pushOutbox();
    expect(sentRpcs).toEqual([]);
    expect((await outbox.allOps()).length).toBe(1);
  });
});

describe('old entries written before tagging', () => {
  const putRaw = async (db, ops) => {
    const tx = db.transaction('outbox', 'readwrite');
    for (const o of ops) await tx.store.put({ createdAt: new Date().toISOString(), attempts: 0, ...o });
    await tx.done;
  };

  it('the tenant the payload names wins; else the shop whose cache is here; else kept unknown', async () => {
    const { outbox, db } = await load();
    await putRaw(db, [
      { opId: 'p', table: 'process_sale', type: 'rpc', payload: { p_id: 'x', p_tenant_id: 'shop-P' } },
      { opId: 'f', table: 'expenses', type: 'insert', payload: { id: 'e' } },
    ]);
    expect(await outbox.adoptUntaggedOps('shop-A')).toBe(2);
    const byId = Object.fromEntries((await outbox.allOps()).map((o) => [o.opId, o.tenantId]));
    expect(byId).toEqual({ p: 'shop-P', f: 'shop-A' });
  });

  it('with no payload tenant and no known shop it stays untagged and is never sent', async () => {
    const { outbox, sync, db } = await load();
    await putRaw(db, [{ opId: 'u', table: 'expenses', type: 'insert', payload: { id: 'e' } }]);
    expect(await outbox.adoptUntaggedOps(null)).toBe(0);
    outbox.setActiveOwner('shop-B');
    await sync.pushOutbox();
    expect(sentRpcs).toEqual([]);
    expect((await outbox.allOps())[0].tenantId).toBeUndefined();
  });
});

describe('handleShopSignIn', () => {
  it('shop switch: previous shop\'s bills are KEPT, cache cleared, one notice', async () => {
    const mods = await load();
    const { outbox, cache } = mods;
    await cache.setMeta('cacheTenantId', 'shop-A');
    await cache.putRecords('products', [{ id: 'p1', tenant_id: 'shop-A', name: 'Rice' }]);
    outbox.setActiveOwner('shop-A');
    await outbox.enqueueAll([sale('a1'), sale('a2'), sale('a3')]);

    const res = await handleShopSignIn({ tenantId: 'shop-B', ownerKey: 'shop-B', deps: depsFrom(mods) });

    expect(res).toMatchObject({ ok: true, switched: true, cleared: true, keptTotal: 3, keptBills: 3 });
    expect(res.notice).toBe('3 bills from the previous shop on this computer have not been sent. '
      + 'They are kept and will be sent when that shop signs in again.');
    expect((await outbox.allOps()).length).toBe(3);
    expect(await cache.getRecords('products')).toEqual([]);
    expect(await cache.getMeta('cacheTenantId')).toBe('shop-B');
    expect(outbox.getActiveOwner()).toBe('shop-B');
  });

  it('legacy untagged ops on a switch are adopted by the previous shop and kept', async () => {
    const mods = await load();
    const { outbox, cache, db, sync } = mods;
    await cache.setMeta('cacheTenantId', 'shop-A');
    const tx = db.transaction('outbox', 'readwrite');
    await tx.store.put({ opId: 'old', table: 'process_sale', type: 'rpc', payload: { p_id: 'o' }, createdAt: '2026-11-01', attempts: 0 });
    await tx.done;

    const res = await handleShopSignIn({ tenantId: 'shop-B', ownerKey: 'shop-B', deps: depsFrom(mods) });
    expect(res.keptTotal).toBe(1);
    expect(res.notice).toBe('1 bill from the previous shop on this computer has not been sent. '
      + 'It is kept and will be sent when that shop signs in again.');
    expect((await outbox.allOps())[0].tenantId).toBe('shop-A');
    await sync.pushOutbox();
    expect(sentRpcs).toEqual([]);
  });

  it('same shop signing in again: nothing cleared, no notice', async () => {
    const mods = await load();
    await mods.cache.setMeta('cacheTenantId', 'shop-A');
    await mods.cache.putRecords('products', [{ id: 'p1', tenant_id: 'shop-A' }]);
    mods.outbox.setActiveOwner('shop-A');
    await mods.outbox.enqueue(sale('a1'));
    const res = await handleShopSignIn({ tenantId: 'shop-A', ownerKey: 'shop-A', deps: depsFrom(mods) });
    expect(res).toMatchObject({ switched: false, cleared: false, keptTotal: 0, notice: null });
    expect((await mods.cache.getRecords('products')).length).toBe(1);
  });

  it('switch with nothing unsent: cache cleared, no notice', async () => {
    const mods = await load();
    await mods.cache.setMeta('cacheTenantId', 'shop-A');
    const res = await handleShopSignIn({ tenantId: 'shop-B', ownerKey: 'shop-B', deps: depsFrom(mods) });
    expect(res).toMatchObject({ switched: true, cleared: true, notice: null });
  });

  it('outbox unreadable at switch time: nothing is cleared and the switch is retried next time', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const deps = {
      getMeta: async () => 'shop-A',
      setMeta: vi.fn(async () => {}),
      clearAll: vi.fn(async () => {}),
      readAllOpsStrict: async () => { throw new Error('IDB broken'); },
      adoptUntaggedOps: async () => 0,
      setActiveOwner: vi.fn(),
      opBelongsTo: () => false,
      isBillOp: () => true,
    };
    const res = await handleShopSignIn({ tenantId: 'shop-B', ownerKey: 'shop-B', deps });
    expect(res.ok).toBe(false);
    expect(res.cleared).toBe(false);
    expect(deps.clearAll).not.toHaveBeenCalled();
    expect(deps.setMeta).not.toHaveBeenCalled();
    expect(deps.setActiveOwner).toHaveBeenCalledWith('shop-B');
    expect(console.error).toHaveBeenCalled();
  });

  it('adoption failing also clears nothing', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const clearAll = vi.fn();
    const res = await handleShopSignIn({
      tenantId: 'shop-B', ownerKey: 'shop-B',
      deps: {
        getMeta: async () => 'shop-A', setMeta: vi.fn(), clearAll,
        readAllOpsStrict: async () => [], adoptUntaggedOps: async () => { throw new Error('no-db'); },
        setActiveOwner: () => {}, opBelongsTo: () => false, isBillOp: () => false,
      },
    });
    expect(res.ok).toBe(false);
    expect(clearAll).not.toHaveBeenCalled();
  });
});

describe('wording', () => {
  it('notice counts bills and other changes', () => {
    expect(shopSwitchNotice(0, 0)).toBe(null);
    expect(shopSwitchNotice(4, 3)).toBe('3 bills and 1 other change from the previous shop on this computer have not been sent. '
      + 'They are kept and will be sent when that shop signs in again.');
    expect(itemsPhrase(0, 2)).toBe('2 changes');
  });
});

describe('sign-out with unsent work of the current shop', () => {
  it('nothing waiting: signs out without asking', async () => {
    const confirm = vi.fn();
    const res = await confirmSignOut({ readSummary: async () => ({ mine: 0, mineBills: 0 }), confirm });
    expect(res.proceed).toBe(true);
    expect(confirm).not.toHaveBeenCalled();
  });

  it('asks with the count; cancelling keeps the user signed in', async () => {
    const confirm = vi.fn(() => false);
    const res = await confirmSignOut({ readSummary: async () => ({ mine: 3, mineBills: 3 }), confirm });
    expect(res.proceed).toBe(false);
    expect(confirm.mock.calls[0][0]).toBe('3 bills on this computer have not been sent yet. '
      + 'Signing out keeps them, but they are sent only when this shop signs in again. '
      + 'To send now, cancel, connect and press Sync Now. Sign out anyway?');
  });

  it('confirming signs out (and deletes nothing: there is no delete step)', async () => {
    const res = await confirmSignOut({ readSummary: async () => ({ mine: 1, mineBills: 0 }), confirm: () => true });
    expect(res.proceed).toBe(true);
    expect(res.plan.message.startsWith('1 change on this computer has not been sent yet.')).toBe(true);
  });

  it('outbox unreadable: still asks, and says nothing is deleted', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const confirm = vi.fn(() => false);
    const res = await confirmSignOut({ readSummary: async () => { throw new Error('IDB'); }, confirm });
    expect(res.proceed).toBe(false);
    expect(confirm.mock.calls[0][0]).toMatch(/could not check.*does not delete/);
    expect(console.error).toHaveBeenCalled();
  });

  it('another shop\'s kept ops do not trigger the question', () => {
    expect(signOutPlan({ mine: 0, otherShop: 5 })).toEqual({ kind: 'none' });
  });
});
