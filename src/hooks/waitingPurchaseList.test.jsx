import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { emptyDevice, rest } from '../test/calm';

/**
 * A purchase waits in this computer's queue: the lists can be read, but nothing can be sent. It stays on the
 * Purchases list when the page is loaded again. The real hook, device copy, queue and sending; only the server
 * is a stand-in.
 */
const S = vi.hoisted(() => ({}));
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    const run = async () => {
      const rows = table === 'purchases' ? [...S.rows.values()] : table === 'suppliers' ? [{ id: 'S1', tenant_id: S.shop, name: 'Supplier' }] : [];
      S.reads.push(table);
      await S.slow;
      return { data: rows.map((r) => ({ ...r })), error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok, no) => run().then(ok, no) : () => chain) });
    return chain;
  };
  return {
    supabase: { from, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (name, p) => {
      if (S.refuses) return { data: null, error: { code: '23503', status: 409, message: 'violates foreign key constraint' } };
      if (!S.sends) return { data: null, error: new TypeError('Failed to fetch') };
      S.sent.push(p);
      if (name === 'process_purchase') S.rows.set(p.p_id, { id: p.p_id, tenant_id: 'A', total_amount: p.p_total_amount, paid_amount: p.p_paid_amount ?? 0, bill_id: p.p_id, created_at: '2026-12-20T10:00:00Z' });
      return { data: null, error: null };
    },
  };
});
vi.mock('../lib/offline/mode', async (real) => ({ ...(await real()), localFirstEnabled: () => true, outboxEnabled: () => true, isElectron: () => S.desktop }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

let dom; let root; let hook; let outbox;
const settle = (fn, ms = 60) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, ms); }); });
const load = async ({ tenant = 'A', options = { withWaiting: true } } = {}) => {
  const { createRoot } = await import('react-dom/client');
  const { usePurchases } = await import('./usePurchases.js');
  const Probe = () => { const h = usePurchases(tenant, options); React.useEffect(() => { hook = h; }); return null; };
  root = createRoot(dom.container);
  const read = () => S.reads.filter((t) => t === 'supplier_payments').length; const was = read();
  await settle(() => root.render(<Probe />));
  for (let i = 0; i < 100 && read() === was; i += 1) await settle(null, 20);   // the last list it asks for
  await settle();
};
const leave = () => act(async () => root.unmount());
const reload = async (how) => { await leave(); await load(how); };
const line = (id, more) => ({
  id, linked_product_id: 'X1', quantity: 2, total_amount: 50, supplier_id: 'S1', supplier_name: 'Supplier',
  payment_type: 'CREDIT', date: '2026-07-17', notes: 'n', userId: 'u1', bill_no: 'INV 1', ...more,
});
const ids = () => hook.purchases.map((r) => r.id);
const row = (id = 'W1') => hook.purchases.find((r) => r.id === id);
const queue = async () => (await outbox.allOps()).map(({ table, type, payload }) => ({ table, type, payload }));

beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  await emptyDevice();
  Object.assign(S, { rows: new Map([['P1', { id: 'P1', tenant_id: 'A', total_amount: 10, paid_amount: 0, bill_id: 'P1', created_at: '2026-07-01T10:00:00Z' }]]), reads: [], sent: [], shop: 'A', refuses: false, sends: false, slow: null, desktop: false });
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'error').mockImplementation(() => {});
  outbox = await import('../lib/offline/outbox');
  outbox.setActiveOwner('A'); await outbox.clearOps();
});
afterEach(async () => { await leave(); await rest(); await outbox.clearOps(); dom.cleanup(); vi.restoreAllMocks(); });

describe.each([['web', false], ['desktop', true]])('a purchase that waits to be sent, %s', (_n, desktop) => {
  beforeEach(() => { S.desktop = desktop; });

  it.each([
    ['credit', { payment_type: 'CREDIT' }, 0], ['credit, part paid', { payment_type: 'CREDIT', paid_amount: 20 }, 20],
    ['cash', { payment_type: 'CASH' }, 50],
  ])('is on the list again after a reload, the same row: %s', async (_w, more, paid) => {
    await load(); await settle(() => hook.add(line('W1', more)));
    const before = row(); expect(before).toMatchObject({ total_amount: 50, paid_amount: paid, bill_no: 'INV 1' });
    const waiting = await queue();
    await reload();
    expect(ids()).toEqual(['W1', 'P1']);
    expect(row()).toEqual(before);
    expect(await queue()).toEqual(waiting);
    expect(S.sent).toEqual([]);
  });

  it('told apart from the bills of the server until the server has it, on the web only: just added, after a reload, sent', async () => {
    const web = (...list) => (desktop ? [] : list);
    await load(); expect([...hook.unsent]).toEqual([]);
    await settle(() => hook.add(line('W1'))); expect([...hook.unsent]).toEqual(web('W1'));
    await reload(); expect([...hook.unsent]).toEqual(web('W1'));
    S.sends = true; await settle(async () => (await import('../lib/offline/syncEngine')).pushOutbox());
    await settle(() => hook.refetch()); expect([...hook.unsent]).toEqual([]);
  });

  it.each([
    ['two numbers', 'INV 1', 'INV 2', [['INV 1', 40], ['INV 2', 60.5]]],
    ['the same number', 'INV 1', 'inv 1', [['INV 1', 100.5]]],
    ['a number on one only', 'INV 1', null, [['INV 1', 40], [null, 60.5]]],
    ['no number', null, null, [[null, 100.5]]],   // as on main: one bill, entered within ten minutes for one supplier, day and terms
  ])('two waiting purchases of one supplier with %s, also after a reload', async (_w, a, b, bills) => {
    const { groupPurchasesIntoBills } = await import('../lib/bills');
    const shown = () => groupPurchasesIntoBills(hook.purchases.filter((r) => r.id !== 'P1')).map((x) => [x.bill_no, x.total]).sort((x, y) => x[1] - y[1]);
    await load(); await settle(() => hook.add(line('W1', { total_amount: 40, bill_no: a }))); await settle(() => hook.add(line('W2', { total_amount: 60.5, bill_no: b })));
    expect(shown()).toEqual(bills);
    await reload(); expect(shown()).toEqual(bills);
    // a row this device kept before it had the number in it
    const cache = await import('../lib/offline/cache'); const kept = (await cache.getRecords('purchases')).filter((r) => /^W/.test(r.id)).map(({ bill_no: _n, ...r }) => r);
    await cache.putRecords('purchases', kept); await reload(); expect(shown()).toEqual(bills);
  });

  it('stays when the list is read again on the open page', async () => {
    await load(); await settle(() => hook.add(line('W1')));
    await settle(() => hook.refetch());
    expect(ids()).toEqual(['W1', 'P1']);
  });

  it('added while a read is under way: it stays when that read lands', async () => {
    await load();
    let go; S.slow = new Promise((r) => { go = r; });
    await settle(() => { hook.refetch(); }); await settle(() => hook.add(line('W1')));
    await settle(() => go());
    expect(ids()).toEqual(['W1', 'P1']);
  });

  it('sent: once, as the server has it', async () => {
    await load(); await settle(() => hook.add(line('W1'))); await reload();
    S.sends = true; await settle(async () => (await import('../lib/offline/syncEngine')).pushOutbox());
    expect(ids().filter((id) => id === 'W1')).toHaveLength(1);
    await settle(() => hook.refetch());
    expect(ids().sort()).toEqual(['P1', 'W1']); expect(row().bill_id).toBe('W1');
  });

  it('sent, and deleted on the server later: it does not come back', async () => {
    await load(); await settle(() => hook.add(line('W1'))); await reload();
    S.sends = true; await settle(async () => (await import('../lib/offline/syncEngine')).pushOutbox());
    S.rows.delete('W1'); await settle(() => hook.refetch());
    expect(ids()).toEqual(['P1']);
  });

  it('taken out of the queue: gone from the list at the next read', async () => {
    await load(); await settle(() => hook.add(line('W1')));
    await outbox.clearOps(); await settle(() => hook.refetch());
    expect(ids()).toEqual(['P1']);
  });

  it('the device\'s copy of the row is lost: made from what waits in the queue', async () => {
    await load(); await settle(() => hook.add(line('W1', { paid_amount: 20 })));
    const { created_at: _c, ...before } = row(); expect(before.supplier_name).toBe('Supplier');
    await (await import('../lib/offline/cache')).removeRecord('purchases', 'W1');
    await reload();
    expect(row()).toMatchObject(before);
    await settle(() => hook.refetch()); expect(row()).toMatchObject(before);
  });

  it('to another shop and back, with the page open: the same row, with its supplier\'s name', async () => {
    const { createRoot } = await import('react-dom/client'); const { usePurchases } = await import('./usePurchases.js');
    let go; const Probe = () => { const [t, set] = React.useState('A'); const h = usePurchases(t, { withWaiting: true }); React.useEffect(() => { hook = h; go = set; }); return null; };
    const shop = async (id) => { outbox.setActiveOwner(id); S.shop = id; await settle(() => go(id)); for (let i = 0; i < 100 && !hook.suppliers.length; i += 1) await settle(null, 20); await settle(); };
    root = createRoot(dom.container); await settle(() => root.render(<Probe />)); await shop('A');
    await settle(() => hook.add(line('W1'))); const { created_at: _c, ...before } = row(); expect(before.supplier_name).toBe('Supplier');
    await (await import('../lib/offline/cache')).removeRecord('purchases', 'W1');
    await shop('B'); expect(ids()).not.toContain('W1');
    await shop('A');
    expect(row()).toMatchObject(before);
  });

  describe('refused by the server for good', () => {
    beforeEach(() => vi.stubGlobal('navigator', { onLine: true }));   // offline, no refusal counts as one
    afterEach(() => vi.unstubAllGlobals());
    const push = async () => { const { pushOutbox } = await import('../lib/offline/syncEngine'); for (let i = 0; i < 12; i += 1) await settle(() => pushOutbox(), 5); };
    const refused = async () => {
      await load(); await settle(() => hook.add(line('W1'))); expect(ids()).toContain('W1');
      S.refuses = true; await push();
      expect((await outbox.allOps()).map((o) => o.status)).toEqual(['FAILED']);
    };
    it('not on the list at the next read, nor after a reload', async () => {
      await refused(); await settle(() => hook.refetch()); expect(ids()).toEqual(['P1']);
      await reload(); expect(ids()).toEqual(['P1']);
      expect(await outbox.allOps()).toHaveLength(1);
    });
    it('another one that waits is still shown', async () => {
      await refused(); S.refuses = false; await settle(() => hook.add(line('W2'))); await reload();
      expect(ids()).toEqual(['W2', 'P1']);
    });
    it('tried again: it waits again and is shown, and once sent it is there once', async () => {
      await refused(); S.refuses = false; await outbox.resetFailed(); await reload();
      expect(ids()).toEqual(['W1', 'P1']);
      S.sends = true; await push(); await settle(() => hook.refetch());
      expect(ids().sort()).toEqual(['P1', 'W1']); expect(row().bill_id).toBe('W1');
    });
  });

  it('another shop on this computer does not see it', async () => {
    await load(); await settle(() => hook.add(line('W1')));
    outbox.setActiveOwner('B'); await reload({ tenant: 'B' });
    expect(ids()).not.toContain('W1');
  });

  it('only where it is asked for: the other pages keep the server\'s rows, and pay from those', async () => {
    await load(); await settle(() => hook.add(line('W1')));
    await reload({ options: {} });
    expect(ids()).toEqual(['P1']);
  });

  it('no more is read from the server than before', async () => {
    await load(); await leave(); S.reads = [];   // the first load of all also asks which columns there are
    await load({ options: {} }); const usual = [...S.reads].sort();
    S.reads = []; await reload();
    expect([...S.reads].sort()).toEqual(usual);
  });
});
