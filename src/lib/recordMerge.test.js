import { describe, it, expect, vi } from 'vitest';
import {
  mergeRecords, advanceWatermark, sinceWatermark, createIdBatcher, createRecentWrites,
  byCreatedDesc, WATERMARK_OVERLAP_MS,
} from './recordMerge.js';

const T = 'shop-a';
const row = (id, extra = {}) => ({ id, tenant_id: T, updated_at: '2026-11-29T10:00:00Z', created_at: '2026-11-29T09:00:00Z', ...extra });

describe('mergeRecords', () => {
  it('inserts a new row in server order', () => {
    const prev = [row('B', { created_at: '2026-11-29T08:00:00Z' })];
    const { rows, changed } = mergeRecords(prev, [row('A')], { tenantId: T, compare: byCreatedDesc });
    expect(changed).toBe(true);
    expect(rows.map((r) => r.id)).toEqual(['A', 'B']);
  });

  it('updates a row in place with the newer copy', () => {
    const prev = [row('A', { totalAmount: 100 })];
    const { rows } = mergeRecords(prev, [row('A', { totalAmount: 90, updated_at: '2026-11-29T10:05:00Z' })], { tenantId: T });
    expect(rows).toHaveLength(1);
    expect(rows[0].totalAmount).toBe(90);
  });

  it('a void is an update: the row stays, marked voided', () => {
    const prev = [row('A')];
    const { rows } = mergeRecords(prev, [row('A', { voided_at: '2026-11-29T10:06:00Z', updated_at: '2026-11-29T10:06:00Z' })], { tenantId: T });
    expect(rows[0].voided_at).toBeTruthy();
  });

  it('a soft-deleted row is removed', () => {
    const prev = [row('A'), row('B')];
    const { rows, removed } = mergeRecords(prev, [row('A', { deleted_at: '2026-11-29T10:07:00Z', updated_at: '2026-11-29T10:07:00Z' })], { tenantId: T });
    expect(rows.map((r) => r.id)).toEqual(['B']);
    expect(removed).toEqual(['A']);
  });

  it('a hard delete is removed by id', () => {
    const { rows } = mergeRecords([row('A'), row('B')], [], { tenantId: T, removeIds: ['B'] });
    expect(rows.map((r) => r.id)).toEqual(['A']);
  });

  it('an older copy arriving late never rolls a row back (out-of-order answers)', () => {
    const prev = [row('A', { paidAmount: 50, updated_at: '2026-11-29T10:10:00Z' })];
    const { rows, changed } = mergeRecords(prev, [row('A', { paidAmount: 0, updated_at: '2026-11-29T10:00:00Z' })], { tenantId: T });
    expect(changed).toBe(false);
    expect(rows[0].paidAmount).toBe(50);
  });

  it('a late, older soft delete does not remove a row that was restored since', () => {
    const prev = [row('A', { updated_at: '2026-11-29T10:10:00Z' })];
    const { rows } = mergeRecords(prev, [row('A', { deleted_at: 'x', updated_at: '2026-11-29T10:00:00Z' })], { tenantId: T });
    expect(rows).toHaveLength(1);
  });

  it('the same row twice is a no-op and keeps the same array (duplicate events)', () => {
    const prev = [row('A')];
    const once = mergeRecords(prev, [row('A')], { tenantId: T });
    expect(once.changed).toBe(false);
    expect(once.rows).toBe(prev);
    const twice = mergeRecords(prev, [row('C'), row('C')], { tenantId: T });
    expect(twice.rows.filter((r) => r.id === 'C')).toHaveLength(1);
  });

  it("refuses another shop's row", () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const prev = [row('A')];
    const { rows, refused, changed } = mergeRecords(prev, [{ ...row('X'), tenant_id: 'shop-b' }, { ...row('A'), tenant_id: 'shop-b', totalAmount: 1 }], { tenantId: T });
    expect(refused).toBe(2);
    expect(changed).toBe(false);
    expect(rows).toEqual(prev);
    warn.mockRestore();
  });

  it('leaves unmentioned rows alone, including unsynced local ones', () => {
    const queued = { id: 'LOCAL', tenant_id: T, created_at: '2026-11-29T11:00:00Z' };   // no updated_at yet
    const { rows } = mergeRecords([queued, row('A')], [row('B')], { tenantId: T, compare: byCreatedDesc });
    expect(rows.map((r) => r.id)).toEqual(['LOCAL', 'A', 'B']);
  });

  it("the server's copy replaces a local optimistic row that has no updated_at", () => {
    const local = { id: 'INV-1', tenant_id: T, paid_amount: 999 };
    const { rows } = mergeRecords([local], [row('INV-1', { paid_amount: 0 })], { tenantId: T });
    expect(rows[0].paid_amount).toBe(0);
  });
});

describe('watermarks', () => {
  it('advance on the newest SERVER updated_at only', () => {
    const w = advanceWatermark(null, [row('A', { updated_at: '2026-11-29T10:00:00Z' }), row('B', { updated_at: '2026-11-29T11:30:00Z' })]);
    expect(w).toBe('2026-11-29T11:30:00.000Z');
    expect(advanceWatermark(w, [row('C', { updated_at: '2026-11-29T09:00:00Z' })])).toBe(w);   // never goes back
    expect(advanceWatermark(w, [])).toBe(w);
    expect(advanceWatermark(null, [])).toBe(null);
  });

  it('the incremental bound is the watermark less the overlap', () => {
    expect(sinceWatermark('2026-11-29T11:30:00Z')).toBe(new Date(Date.parse('2026-11-29T11:30:00Z') - WATERMARK_OVERLAP_MS).toISOString());
    expect(sinceWatermark(null)).toBe(null);
  });

  it('a device clock hours out does not move the bound (clock skew)', () => {
    const rows = [row('A', { updated_at: '2026-11-29T11:30:00Z' })];
    const real = Date.now;
    Date.now = () => Date.parse('2031-01-01T00:00:00Z');
    try {
      expect(sinceWatermark(advanceWatermark(null, rows))).toBe('2026-11-29T11:25:00.000Z');
    } finally { Date.now = real; }
  });

  it('a row committed a little after the watermark was taken is inside the overlap', () => {
    // Server stamps updated_at at transaction START; a slow transaction can
    // commit after a read that saw a later row. The overlap re-reads it.
    const wm = '2026-11-29T11:30:00Z';
    const late = Date.parse('2026-11-29T11:28:00Z');
    expect(late > Date.parse(sinceWatermark(wm))).toBe(true);
  });
});

describe('createIdBatcher', () => {
  it('collapses a burst into one flush per window, ids de-duplicated', async () => {
    vi.useFakeTimers();
    const flushes = [];
    const b = createIdBatcher({ delayMs: 400, onFlush: (x) => flushes.push(x) });
    b.add('sales', 'S1'); b.add('sales', 'S2'); b.add('sales', 'S1'); b.add('invoices', 'I1');
    await vi.advanceTimersByTimeAsync(399);
    expect(flushes).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(1);
    expect(flushes).toEqual([{ sales: ['S1', 'S2'], invoices: ['I1'] }]);
    vi.useRealTimers();
  });
});

describe('createRecentWrites', () => {
  it('remembers own writes for the TTL only', () => {
    let t = 0;
    const r = createRecentWrites({ ttlMs: 1000, now: () => t });
    r.mark(['A']);
    expect(r.has('A')).toBe(true);
    t = 1001;
    expect(r.has('A')).toBe(false);
  });
});

describe('readBackInto (expenses, clients, suppliers after their own save)', async () => {
  const { createClient } = await import('@supabase/supabase-js');
  const { fakePostgrest } = await import('./fakePostgrest.testutil.js');
  const { readBackInto, byDateDesc: byDate } = await import('./recordMerge.js');
  const mk = (tables) => {
    const pg = fakePostgrest(tables);
    const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false } });
    let rows = (tables.expenses || []).filter((r) => !r.deleted_at);
    const setRows = (fn) => { rows = fn(rows); };
    return { pg, client, setRows, get rows() { return rows; } };
  };
  const exp = (id, date, extra = {}) => ({ id, tenant_id: T, date, amount: 10, updated_at: '2026-11-29T08:00:00Z', ...extra });

  it('one request for the saved row; inserted, updated and deleted rows all land', async () => {
    const c = mk({ expenses: [exp('E1', '2026-11-27'), exp('E2', '2026-11-28')] });
    const cache = { put: vi.fn(), remove: vi.fn() };
    const onFail = vi.fn();
    c.pg.upsert('expenses', exp('E3', '2026-11-29'));
    await readBackInto({ client: c.client, table: 'expenses', tenantId: T, ids: ['E3'], setRows: c.setRows, compare: byDate, cache, onFail });
    expect(c.pg.requests).toHaveLength(1);
    expect(c.pg.requests[0].params).toMatchObject({ id: 'in.(E3)', tenant_id: `eq.${T}` });
    expect(c.rows.map((r) => r.id)).toEqual(['E3', 'E2', 'E1']);
    c.pg.upsert('expenses', { id: 'E2', amount: 99, updated_at: '2026-11-29T09:00:00Z' });
    await readBackInto({ client: c.client, table: 'expenses', tenantId: T, ids: ['E2'], setRows: c.setRows, compare: byDate, cache, onFail });
    expect(c.rows.find((r) => r.id === 'E2').amount).toBe(99);
    c.pg.upsert('expenses', { id: 'E1', deleted_at: '2026-11-29T09:01:00Z', updated_at: '2026-11-29T09:01:00Z' });
    await readBackInto({ client: c.client, table: 'expenses', tenantId: T, ids: ['E1'], setRows: c.setRows, compare: byDate, cache, onFail });
    expect(c.rows.map((r) => r.id)).toEqual(['E3', 'E2']);
    expect(cache.remove).toHaveBeenCalledWith('expenses', ['E1']);
    expect(onFail).not.toHaveBeenCalled();
  });

  it('a failed read-back falls back to the full read and never throws', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const onFail = vi.fn(async () => {});
    const out = await readBackInto({
      client: { from: () => { throw new TypeError('Failed to fetch'); } },
      table: 'expenses', tenantId: T, ids: ['E1'], setRows: () => {}, onFail,
    });
    expect(out.ok).toBe(false);
    expect(onFail).toHaveBeenCalledTimes(1);
    err.mockRestore();
  });
});
