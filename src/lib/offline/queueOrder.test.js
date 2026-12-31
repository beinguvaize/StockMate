import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

// A queued bill and the "amount received" that follows it are two entries.
// They must be sent in that order, and an update the server had no row for
// must never be thrown away. Real outbox, engine and REST helpers; the server
// answers like PostgREST: a PATCH that matches nothing is not an error.
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
let M; let sales; let calls; let refuse; let dieAfter;

const json = (body, status = 200) => new Response(status === 204 ? null : JSON.stringify(body), { status });
const server = async (input, init) => {
  const url = new URL(String(input?.url || input)); const body = init?.body ? JSON.parse(init.body) : {};
  let res;
  if (url.pathname.endsWith('/rpc/process_sale')) {
    calls.push(`bill ${body.p_id}`);
    if (refuse) return json({ message: 'no stock', code: 'P0001' }, 400);
    if (!sales.has(body.p_id)) sales.set(body.p_id, { id: body.p_id, paidAmount: body.p_paid_amount, amount_received: null, times: 1 });
    res = json({ ok: true });
  } else {
    const row = sales.get(url.searchParams.get('id').slice(3));
    calls.push(`update ${url.searchParams.get('id').slice(3)}`);
    if (row) Object.assign(row, body);
    const headers = new Headers(init.headers);
    res = headers.get('Prefer') === 'return=representation' ? json(row ? [row] : []) : json(null, 204);
  }
  if (dieAfter && calls.length === dieAfter) return new Promise(() => {});   // the tab is closed before the answer
  return res;
};
const saleOps = (id, received = 500) => [
  { table: 'process_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: T, p_paid_amount: 480 } },
  { table: 'sales', type: 'update', payload: { id, discount: 20 } },
  { table: 'sales', type: 'update', payload: { id, amount_received: received } },
];
const load = async () => { M = { outbox: await import('./outbox.js'), eng: await import('./syncEngine.js'), db: await import('./db.js') }; M.outbox.setActiveOwner(T); };

beforeAll(() => {
  installMiniDom();
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400 * 3650, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = (...a) => server(...a);
});
beforeEach(async () => {
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Chrome/131', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.resetModules(); await load(); await M.outbox.clearOps();
  sales = new Map(); calls = []; refuse = false; dieAfter = 0;
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

describe('a queued bill goes before what follows it', () => {
  it('24 bills: every amount received reaches the server', async () => {
    for (let i = 0; i < 24; i += 1) await M.outbox.enqueueAll(saleOps(`B${i}`, 500 + i));   // eslint-disable-line no-await-in-loop
    await M.eng.pushOutbox();
    expect([...sales.values()].filter((s) => s.amount_received == null)).toEqual([]);
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it('whatever the clock says: a later entry never goes first', async () => {
    vi.useFakeTimers({ toFake: ['Date'], now: Date.parse('2026-12-10T10:00:00Z') });
    await M.outbox.enqueueAll(saleOps('C1').slice(0, 1));
    vi.setSystemTime(Date.parse('2026-12-10T08:00:00Z'));     // the clock was put back
    await M.outbox.enqueueAll(saleOps('C1').slice(1));
    expect((await M.outbox.allOps()).map((o) => o.type)).toEqual(['rpc', 'update', 'update']);
    expect((await M.outbox.readAllOpsStrict()).map((o) => o.type)).toEqual(['rpc', 'update', 'update']);
  });

  it('bills queued by the version before this one, too', async () => {
    const db = await M.db.getDb();
    for (let i = 0; i < 24; i += 1) {
      for (const op of saleOps(`D${i}`)) await db.add('outbox', { opId: crypto.randomUUID(), ...op, createdAt: '2026-12-10T10:00:00.000Z', attempts: 0, tenantId: T });   // eslint-disable-line no-await-in-loop
    }
    await M.outbox.enqueueAll(saleOps('NEW'));
    await M.eng.pushOutbox();
    expect(calls.slice(-3)).toEqual(['bill NEW', 'update NEW', 'update NEW']);
    expect([...sales.values()].filter((s) => s.amount_received !== 500)).toEqual([]);
  });
});

describe('two tabs queueing at the same instant', () => {
  // Both read the last number before either has written, so they share numbers.
  // Between two bills rung up at the same instant neither is "first"; what
  // must hold is each bill before its own updates, everything sent once, and
  // the same order at every read.
  it('share numbers, and still: each bill before its updates, once, one steady order', async () => {
    vi.useFakeTimers({ toFake: ['Date'], now: Date.parse('2026-12-10T10:00:00Z') });
    const tabA = M; vi.resetModules(); await load(); const tabB = M;
    expect(tabB.outbox).not.toBe(tabA.outbox);
    for (let i = 0; i < 12; i += 1) await Promise.all([tabA.outbox.enqueueAll(saleOps(`A${i}`)), tabB.outbox.enqueueAll(saleOps(`B${i}`))]);   // eslint-disable-line no-await-in-loop
    const ops = await M.outbox.allOps();
    expect(ops).toHaveLength(72);
    expect(new Set(ops.map((o) => o.seq)).size).toBeLessThan(72);          // the overlap is real
    const order = ops.map((o) => o.opId);
    expect((await tabA.outbox.allOps()).map((o) => o.opId)).toEqual(order);
    expect((await M.outbox.readAllOpsStrict()).map((o) => o.opId)).toEqual(order);
    const round = (c) => Number(c.match(/[AB](\d+)$/)[1]);
    await M.eng.pushOutbox();
    for (const id of sales.keys()) expect(calls.filter((c) => c.endsWith(` ${id}`))).toEqual([`bill ${id}`, `update ${id}`, `update ${id}`]);
    expect(calls.map(round)).toEqual(calls.map(round).sort((x, y) => x - y)); // a later bill never passes an earlier one
    expect([...sales.values()].filter((x) => x.amount_received !== 500 || x.times !== 1)).toEqual([]);
    expect(sales.size).toBe(24);
    expect(await M.outbox.allOps()).toEqual([]);
  });
});

describe('an update the server had no row for is kept', () => {
  it('stays in the queue with the reason, and goes when the row is there', async () => {
    await M.outbox.enqueueAll(saleOps('E1').slice(2));
    expect(await M.eng.pushOutbox()).toMatchObject({ sent: 0 });
    const [op] = await M.outbox.allOps();
    expect(op.lastError).toMatch(/No matching row/);
    sales.set('E1', { id: 'E1' });
    expect(await M.eng.pushOutbox()).toMatchObject({ sent: 1 });
    expect(sales.get('E1').amount_received).toBe(500);
  });

  it('waits behind a refused bill without using up its own tries', async () => {
    refuse = true; await M.outbox.enqueueAll(saleOps('F1'));
    await M.eng.pushOutbox(); await M.eng.pushOutbox();
    expect(calls).toEqual(['bill F1', 'bill F1']);
    expect((await M.outbox.allOps()).map((o) => o.attempts)).toEqual([2, 0, 0]);
    refuse = false; await M.eng.pushOutbox();
    expect(sales.get('F1').amount_received).toBe(500);
    expect(await M.outbox.allOps()).toEqual([]);
  });
});

it.each([1, 2, 3])('closed during call %i, then reopened: one bill, amount received recorded', async (n) => {
  await M.outbox.enqueueAll(saleOps('G1'));
  dieAfter = n; M.eng.pushOutbox();
  await vi.waitFor(() => expect(calls).toHaveLength(n));
  dieAfter = 0; vi.resetModules(); await load();
  await M.eng.pushOutbox();
  expect([...sales.values()]).toEqual([expect.objectContaining({ id: 'G1', paidAmount: 480, amount_received: 500, times: 1 })]);
  expect(await M.outbox.allOps()).toEqual([]);
});

describe('an update whose row is not there', () => {
  const passes = async (n) => { for (let i = 0; i < n; i += 1) await M.eng.pushOutbox(); };
  const table = (rows, { refuseInsert = false } = {}) => {
    const real = globalThis.fetch; const seen = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = new URL(String(input?.url || input)); const name = url.pathname.split('/').pop();
      if (name !== 'products' && name !== 'suppliers') return real(input, init);
      const body = JSON.parse(init.body); seen.push(`${init.method} ${name}`);
      if (init.method === 'POST') {
        if (rows.has(body.id)) return json({ message: 'duplicate key', code: '23505' }, 409);
        if (refuseInsert) return json({ message: 'refused', code: 'P0001' }, 400);
        rows.set(body.id, body); return json(null, 201);
      }
      const row = rows.get(url.searchParams.get('id').slice(3));
      if (row) Object.assign(row, body);
      return new Headers(init.headers).get('Prefer') === 'return=representation' ? json(row ? [row] : []) : json(null, 204);
    });
    return seen;
  };

  it('a bill not in the queue: "not sent" with the reason after 6 tries, then no more requests until Retry All', async () => {
    await M.outbox.enqueueAll(saleOps('H1').slice(2));
    await passes(12);
    expect(calls).toHaveLength(6);
    expect(await M.outbox.allOps()).toEqual([expect.objectContaining({ status: 'FAILED', attempts: 6, lastError: expect.stringMatching(/No matching row/) })]);
    sales.set('H1', { id: 'H1' });
    await passes(2);
    expect(calls).toHaveLength(6);
    expect(await M.outbox.resetFailed()).toBe(1);
    await passes(1);
    expect(sales.get('H1').amount_received).toBe(500);
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it('given up on, it does not hold back other bills', async () => {
    await M.outbox.enqueueAll(saleOps('H2').slice(2)); await passes(6);
    await M.outbox.enqueueAll(saleOps('H3')); await passes(1);
    expect(sales.get('H3').amount_received).toBe(500);
    expect(await M.outbox.allOps()).toHaveLength(1);
  });

  it('a bill update refused for another reason is still tried on every sync', async () => {
    await M.outbox.enqueueAll(saleOps('H4').slice(2));
    const spy = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => json({ message: 'closed day', code: 'P0001' }, 400));
    await passes(9);
    expect(spy).toHaveBeenCalledTimes(9);
  });

  it('behind a bill that stays refused it never gives up', async () => {
    refuse = true; await M.outbox.enqueueAll(saleOps('H5')); await passes(10);
    refuse = false; await passes(1);
    expect(sales.get('H5').amount_received).toBe(500);
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it.each(['products', 'suppliers'])('%s, with no insert waiting: one request and gone, as before', async (name) => {
    const seen = table(new Map());
    await M.outbox.enqueue({ table: name, type: 'update', payload: { id: 'P1', name: 'New' } });
    await passes(3);
    expect(seen).toEqual([`PATCH ${name}`]);
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it('behind its own refused insert it waits, uses up no try, and lands after it', async () => {
    const rows = new Map(); const opts = { refuseInsert: true }; table(rows, opts);
    await M.outbox.enqueue({ table: 'products', type: 'insert', payload: { id: 'P2', name: 'Old' } });
    await M.outbox.enqueue({ table: 'products', type: 'update', payload: { id: 'P2', name: 'New' } });
    await passes(8);
    expect((await M.outbox.allOps()).map((o) => [o.type, o.attempts])).toEqual([['insert', 8], ['update', 0]]);
    vi.restoreAllMocks(); table(rows); await passes(1);
    expect(rows.get('P2').name).toBe('New');
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it('its insert is refused because the row is already there: the update still lands', async () => {
    const rows = new Map([['P3', { id: 'P3', name: 'Old' }]]); table(rows);
    await M.outbox.enqueue({ table: 'products', type: 'insert', payload: { id: 'P3', name: 'Old' } });
    await M.outbox.enqueue({ table: 'products', type: 'update', payload: { id: 'P3', name: 'New' } });
    await passes(1);
    expect(rows.get('P3').name).toBe('New');
    expect((await M.outbox.allOps()).map((o) => o.type)).toEqual(['insert']);
  });
});
