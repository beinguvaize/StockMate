import 'fake-indexeddb/auto';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

/** Discarding a refused bill: the real queue, device copy and lock rule; only the server is a stand-in. */
const S = vi.hoisted(() => ({ syncing: false }));
vi.mock('./offline/mode.js', async (o) => ({ ...(await o()), isElectron: () => true, localFirstEnabled: () => true, outboxEnabled: () => true }));
vi.mock('./supabase', () => ({ supabase: {}, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('./offline/syncEngine', async (o) => ({ ...(await o()), getSyncing: () => S.syncing }));
const outbox = await import('./offline/outbox');
const { getRecords, putRecords } = await import('./offline/cache');
const { discardRefused, isRefused, queueCards } = await import('./discardRefused');
const { discardNotes } = await import('./discardNotes');
const { askServerHas } = await import('./askServerHas');

const T = 't1';
const refuse = (opId, lastCode = 'DB-03') => outbox.bumpAttempts(opId, { lastError: 'NEGATIVE_STOCK_BLOCKED: Rice has 1 in stock and this bill needs 2', lastCode, status: 'FAILED' });
const add = (table, payload, type = 'rpc') => outbox.enqueue({ table, type, payload });
const bill = async (id, { refused = true, tenant = T } = {}) => {
  const opId = await add('process_sale', { p_id: id, p_tenant_id: tenant, p_shop_id: 'C1', p_total_amount: 1840, p_items: [{ id: 'P1', quantity: 2 }] });
  if (refused) await refuse(opId);
  return opId;
};
const pay = (id, bills, amount = 500) => add('settle_client_payment', { p_id: id, p_tenant_id: T, p_client_id: 'C1', p_amount: amount, p_bills: bills });
const change = (id) => add('sales', { id, amount_received: 2000 }, 'update');
const left = async () => (await outbox.readAllOpsStrict()).map((o) => `${o.table} ${o.payload.p_id || o.payload.id}`);

/** The server: what it has, who it takes this sign-in for, and what goes wrong on the way. */
let server;
const client = {
  rpc: async () => { server.asked.push('who'); server.onAsk?.('who'); return server.fail ? { data: null, error: server.fail } : { data: server.who, error: null }; },
  from: (table) => {
    const where = {};
    const q = {
      select: () => q, limit: () => q,
      eq: (k, v) => { where[k] = v; return q; },
      in: (k, v) => { where[k] = v; return q; },
      then: (ok, no) => Promise.resolve().then(() => {
        server.asked.push(where.id ? `${table} ${where.id}` : table);
        server.onAsk?.(table, where.id);
        if (server.fail) return { data: null, error: server.fail };
        const rows = server.who === where.tenant_id && !server.hides.includes(table) ? server[table] || [] : [];
        return { data: rows.filter((r) => !where.id || [].concat(where.id).includes(r.id)), error: null };
      }).then(ok, no),
    };
    return q;
  },
};
const ask = (kind, id) => askServerHas(client, T, kind, id);
const discard = (opId, more) => discardRefused(opId, { tenantId: T, by: 'Ravi', about: { number: 'INV-0412', customer: 'Green Leaf Mart' }, client, ask, ...more });
let locks;

beforeEach(async () => {
  S.syncing = false;
  server = { who: T, asked: [], hides: [], fail: null, onAsk: null, sales: [{ id: 'OLD' }], expenses: [{ id: 'E-OLD' }], client_payments: [{ id: 'CP-OLD' }], clients: [{ id: 'C1', tenant_id: T, outstanding_balance: 100 }], products: [{ id: 'P1', tenant_id: T, stock: 9 }] };
  locks = { held: false, busy: false, request: async (_n, _h, fn) => { if (locks.busy) return fn(null); locks.held = true; try { return await fn({}); } finally { locks.held = false; } } };
  vi.stubGlobal('navigator', { locks, onLine: true, userAgent: 'test' });
  const kept = new Map();
  vi.stubGlobal('localStorage', { getItem: (k) => kept.get(k) ?? null, setItem: (k, v) => kept.set(k, String(v)), removeItem: (k) => kept.delete(k) });
  for (const m of ['error', 'warn']) vi.spyOn(console, m).mockImplementation(() => {});
  outbox.setActiveOwner(T); await outbox.clearOps();
});
afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); outbox.setActiveOwner(null); });

describe('the server does not have it', () => {
  it('the bill goes with its own payment and change, under the lock; everything else stays', async () => {
    const opId = await bill('B1'); await pay('CP1', ['B1']); await change('B1');
    await pay('CP4', ['SALE:B1', 'INV-B1'], 40);
    await bill('B2', { refused: false }); await change('B2'); await pay('CP2', ['B2']); await pay('CP3', []);
    const when = []; server.onAsk = () => when.push(locks.held);
    const res = await discard(opId);
    expect(res.kind).toBe('discarded');
    expect(res.payments.map((p) => p.amount)).toEqual([500, 40]); expect(res.changes).toBe(1);
    expect(await left()).toEqual(['process_sale B2', 'sales B2', 'settle_client_payment CP2', 'settle_client_payment CP3']);
    expect(when.slice(0, 4)).toEqual([true, true, true, true]);
  });

  it('the bill and its invoice leave this device, and the balance and stock are the server\'s again', async () => {
    const opId = await bill('B1');
    await putRecords('sales', [{ id: 'B1', tenant_id: T }, { id: 'OLD', tenant_id: T }]);
    await putRecords('invoices', [{ id: 'INV-B1', tenant_id: T, sale_id: 'B1' }]);
    await putRecords('clients', [{ id: 'C1', tenant_id: T, name: 'One', outstanding_balance: 1940 }]);
    await putRecords('products', [{ id: 'P1', tenant_id: T, name: 'Rice', stock: 7 }]);
    await discard(opId);
    expect((await getRecords('sales')).map((r) => r.id)).toEqual(['OLD']);
    expect(await getRecords('invoices')).toEqual([]);
    expect((await getRecords('clients'))[0]).toMatchObject({ name: 'One', outstanding_balance: 100 });
    expect((await getRecords('products'))[0]).toMatchObject({ name: 'Rice', stock: 9 });
  });

  it('a payment for this bill and another one stays, and is told of', async () => {
    const opId = await bill('B1'); await pay('CP1', ['B1', 'B2'], 900);
    const res = await discard(opId);
    expect(res).toMatchObject({ kind: 'discarded', payments: [], shared: [{ amount: 900 }] });
    expect(await left()).toEqual(['settle_client_payment CP1']);
  });

  it('a payment added while the server is being asked goes too', async () => {
    const opId = await bill('B1');
    let added; server.onAsk = (t, id) => { if (id === 'B1') added = change('B1'); };
    expect((await discard(opId)).kind).toBe('discarded'); await added;
    expect(await left()).toEqual([]);
  });

  it('a note is kept: who, when, what, amount; twenty at most, for this shop only', async () => {
    for (let i = 0; i < 22; i += 1) await discard(await bill(`B${i}`));
    const notes = discardNotes(T);
    expect(notes).toHaveLength(20);
    expect(notes[0]).toMatchObject({ what: 'bill', id: 'B21', by: 'Ravi', amount: 1840, number: 'INV-0412', customer: 'Green Leaf Mart', code: 'DB-03' });
    expect(Math.abs(Date.now() - Date.parse(notes[0].at))).toBeLessThan(60_000);
    expect(discardNotes('t2')).toEqual([]);
  });

  it('a refused payment on its own', async () => {
    const opId = await pay('CP1', ['OLD']); await refuse(opId, 'DB-06');
    expect(await discard(opId)).toMatchObject({ kind: 'discarded' });
    expect(server.asked).toContain('client_payments CP1');
    expect(await left()).toEqual([]);
    expect(discardNotes(T)[0]).toMatchObject({ what: 'payment', amount: 500 });
  });
});

describe('the server has it', () => {
  it('the answer was lost, then a refusal: nothing is discarded, the bill leaves the queue as sent, its payment and change stay', async () => {
    const opId = await bill('B1'); await pay('CP1', ['B1']); await change('B1');
    server.sales.push({ id: 'B1', totalAmount: 1840 });
    expect(await discard(opId)).toMatchObject({ kind: 'saved', row: { totalAmount: 1840 }, payments: [{ amount: 500 }], changes: 1 });
    expect(await left()).toEqual(['settle_client_payment CP1', 'sales B1']);
    expect(discardNotes(T)).toEqual([]);
  });

  it('pressed once more: it says the same again', async () => {
    const opId = await bill('B1'); server.sales.push({ id: 'B1', totalAmount: 1840 });
    await discard(opId); expect(await discard(opId)).toMatchObject({ kind: 'saved', row: { totalAmount: 1840 } });
  });

  it('its own payment is there though the bill is not: nothing is touched', async () => {
    const opId = await bill('B1'); await pay('CP1', ['B1']);
    server.client_payments.push({ id: 'CP1' });
    expect(await discard(opId)).toMatchObject({ kind: 'kept' });
    expect(await left()).toHaveLength(2);
  });
});

describe('it cannot be sure: nothing is discarded, and it says why', () => {
  const kept = async (opId, why) => {
    const before = await left();
    expect(await discard(opId)).toMatchObject({ kind: 'kept', why: expect.stringMatching(why) });
    expect(await left()).toEqual(before); expect(discardNotes(T)).toEqual([]);
  };
  it.each([
    ['no internet', () => { navigator.onLine = false; }, /no internet/i],
    ['no answer', () => { server.fail = new TypeError('Failed to fetch'); }, /did not answer/],
    ['a refused read', () => { server.fail = { code: '42501', message: 'permission denied for table sales' }; }, /permission denied/],
    ['signed out: every read is empty', () => { server.who = null; }, /sign-in/],
    ['signed in to another shop', () => { server.who = 't2'; }, /sign-in/],
    ['the sign-in is lost during the read', () => { server.onAsk = (t) => { if (t === 'sales') server.who = null; }; }, /does not take this sign-in/],
    ['the rights hide the bills', () => { server.hides = ['sales']; }, /Save another bill, then discard this one/],
    ['another tab is sending', () => { locks.busy = true; }, /sending now/],
    ['this tab is sending', () => { S.syncing = true; }, /sending now/],
    ['a browser that cannot hold the other tabs', () => { navigator.locks = undefined; }, /browser/],
  ])('%s', async (_w, wrong, why) => { const opId = await bill('B1'); await pay('CP1', ['B1']); wrong(); await kept(opId, why); });

  it('a waiting bill, and one the server never said no to', async () => {
    await kept(await bill('B1', { refused: false }), /not refused/);
    const lost = await bill('B2', { refused: false }); await outbox.bumpAttempts(lost, { lastError: 'timed out', lastCode: 'NET-03', status: 'FAILED' });
    await kept(lost, /not refused/); expect(server.asked).toEqual([]);
  });

  it('another shop\'s entry', async () => {
    outbox.setActiveOwner('t2'); const opId = await bill('B1', { tenant: 't2' }); outbox.setActiveOwner(T);
    await kept(opId, /another shop/); expect(server.asked).toEqual([]);
  });

  it('signed out, or changed shop, while the server was asked', async () => {
    const opId = await bill('B1'); server.onAsk = (t) => { if (t === 'sales') outbox.setActiveOwner(null); };
    await kept(opId, /another shop/);
  });

  it('sent from another tab while the dialog was open: it is gone, and nothing else is touched', async () => {
    const opId = await bill('B1'); await change('B1'); await outbox.removeOp(opId);
    await kept(opId, /not in the list any more/);
  });

  it('queued twice, and one of the two still waits', async () => {
    const opId = await bill('B1'); await bill('B1', { refused: false });
    await kept(opId, /not refused/);
  });

  it('the device does not let go of the bill: its payment is not taken either', async () => {
    const opId = await bill('B1'); await pay('CP1', ['B1']);
    vi.spyOn(IDBObjectStore.prototype, 'delete').mockImplementation(() => { throw new Error('disk'); });
    await kept(opId, /could not take it out/);
  });

  it('a kind the server cannot be asked about', async () => {
    const opId = await add('settle_sale_payment', { p_sale_id: 'OLD', p_op_id: 'x', p_tenant_id: T, p_amount: 5 }); await refuse(opId, 'DB-06');
    await kept(opId, /cannot be asked/);
  });
});

describe('pressed twice', () => {
  it('on a slow net: the second press joins the first', async () => {
    const opId = await bill('B1');
    const [a, b] = await Promise.all([discard(opId), discard(opId)]);
    expect([a.kind, b.kind]).toEqual(['discarded', 'discarded']);
    expect(server.asked.filter((x) => x === 'sales B1')).toHaveLength(1); expect(discardNotes(T)).toHaveLength(1);
  });
  it('once more after it is gone, as in another tab: still discarded', async () => {
    const opId = await bill('B1'); await discard(opId);
    expect(await discard(opId)).toMatchObject({ kind: 'discarded', whole: true }); expect(discardNotes(T)).toHaveLength(1);
  });
});

describe('a new expense', () => {
  const expense = async (id) => { const opId = await add('expenses', { id, tenant_id: T, amount: 250, category: 'Tea' }, 'insert'); await refuse(opId, 'DB-02'); return opId; };
  it('the server does not have it: it goes with its later change, and leaves this device', async () => {
    const opId = await expense('E1'); await add('expenses', { id: 'E1', tenant_id: T, amount: 300 }, 'update'); await add('expenses', { id: 'E-OLD', tenant_id: T, amount: 9 }, 'update');
    await putRecords('expenses', [{ id: 'E1', tenant_id: T }]);
    expect(queueCards(await outbox.allOps(), T).map((c) => [c.kind, c.changes.length])).toEqual([['expense', 1], ['change', 0]]);
    expect(await discard(opId)).toMatchObject({ kind: 'discarded', changes: 1 });
    expect(await left()).toEqual(['expenses E-OLD']); expect(await getRecords('expenses')).toEqual([]);
    expect(discardNotes(T)[0]).toMatchObject({ what: 'expense', amount: 250 });
  });
  it('the server has it: nothing is discarded', async () => {
    const opId = await expense('E1'); server.expenses.push({ id: 'E1', amount: 250 });
    expect(await discard(opId)).toMatchObject({ kind: 'saved', row: { amount: 250 } }); expect(discardNotes(T)).toEqual([]);
  });
  it('a refused change of a saved expense stays: it can still be sent', async () => {
    const opId = await add('expenses', { id: 'E-OLD', tenant_id: T, amount: 9 }, 'update'); await refuse(opId);
    expect(await discard(opId)).toMatchObject({ kind: 'kept' }); expect(await left()).toHaveLength(1);
  });
});

describe('a new product, and changes that stand alone', () => {
  const product = async (id) => { const opId = await add('products', { id, tenant_id: T, name: 'Rice', stock: 5 }, 'insert'); await refuse(opId, 'PLAN-01'); return opId; };
  it('a refused new product takes its changes and its stock changes along', async () => {
    const opId = await product('P9');
    await refuse(await add('products', { id: 'P9', tenant_id: T, sellingPrice: 9 }, 'update'), 'DB-06');
    await add('adjust_inventory_atomic', { p_product_id: 'P9', p_amount: 5, p_tenant_id: T }); await add('products', { id: 'P1', tenant_id: T, name: 'x' }, 'update');
    expect(await discard(opId)).toMatchObject({ kind: 'discarded', changes: 2, whole: true });
    expect(await left()).toEqual(['products P1']); expect(discardNotes(T)[0]).toMatchObject({ what: 'product', name: 'Rice' });
  });
  it('the server has the product: nothing is discarded', async () => {
    const opId = await product('P1'); expect(await discard(opId)).toMatchObject({ kind: 'saved' });
  });
  it.each([
    ['a change of a bill', 'sales', { id: 'GONE', amount_received: 1 }, 'update'],
    ['a change of a product, without a shop in it', 'products', { id: 'GONE' }, 'delete'],
    ['a stock change', 'adjust_inventory_atomic', { p_product_id: 'GONE', p_amount: 5, p_tenant_id: T }, 'rpc'],
  ])('%s whose bill or product was discarded here goes', async (_w, table, payload, type) => {
    const opId = await add(table, payload, type); await refuse(opId, 'DB-06');
    expect(await discard(opId)).toMatchObject({ kind: 'discarded' }); expect(await left()).toEqual([]);
  });
  it('the sync gave up because there was no row to change: that is an answer too', async () => {
    const opId = await change('GONE'); await outbox.bumpAttempts(opId, { lastError: 'No matching row was updated.', lastCode: 'APP-01', status: 'FAILED' });
    expect(await discard(opId)).toMatchObject({ kind: 'discarded' });
  });
  it('a change of a product that the server has stays', async () => {
    const opId = await add('products', { id: 'P1', tenant_id: T }, 'update'); await refuse(opId, 'DB-06');
    expect(await discard(opId)).toMatchObject({ kind: 'kept', why: expect.stringMatching(/has the product it changes/) }); expect(await left()).toHaveLength(1);
  });
});

describe('the list', () => {
  it('a bill carries its own payment and changes; the rest stand alone; refused ones first', async () => {
    await bill('B2', { refused: false }); await bill('B1'); await pay('CP1', ['B1']); await change('B1'); await pay('CP2', ['OLD']);
    const cards = queueCards(await outbox.allOps(), T);
    expect(cards.map((c) => [c.kind, c.op.payload.p_id, c.payments.length, c.changes.length])).toEqual([['bill', 'B1', 1, 1], ['bill', 'B2', 0, 0], ['payment', 'CP2', 0, 0]]);
    expect(isRefused(cards[0].op)).toBe(true);
  });
});
