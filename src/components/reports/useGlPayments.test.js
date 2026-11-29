import { describe, it, expect, vi } from 'vitest';

vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: null }) }));

const { readGlPayments, nextDay } = await import('./useGlPayments');

const T = 'tenant-1';

/** A fake PostgREST builder: records calls, answers from `answer(table, calls)`. */
function fakeFrom(answer) {
  const log = [];
  const from = (table) => {
    const calls = [];
    const b = {};
    for (const m of ['select', 'eq', 'is', 'order', 'gte', 'lte', 'lt', 'not', 'neq', 'or']) {
      b[m] = (...args) => { calls.push([m, ...args]); return b; };
    }
    b.range = (lo, hi) => {
      log.push({ table, calls: [...calls], lo, hi });
      return Promise.resolve(answer(table, calls, lo, hi));
    };
    return b;
  };
  return { from, log };
}

describe('readGlPayments', () => {
  it('reads supplier and client payments in the window, live rows only, once each', async () => {
    const { from, log } = fakeFrom((table, calls) => {
      if (table === 'supplier_payments') {
        return { data: [{ id: 'S1', tenant_id: T, amount: 5 }, { id: 'S2', tenant_id: 'other', amount: 9 }], error: null };
      }
      const undated = calls.some((c) => c[0] === 'or');
      return { data: undated ? [{ id: 'C2', tenant_id: T }, { id: 'C1', tenant_id: T }] : [{ id: 'C1', tenant_id: T }], error: null };
    });
    const out = await readGlPayments(from, T, { start: '2026-11-01', end: '2026-11-30' });
    expect(out.supplierPayments.map((r) => r.id)).toEqual(['S1']);
    expect(out.clientPayments.map((r) => r.id)).toEqual(['C1', 'C2']);

    const sp = log.find((l) => l.table === 'supplier_payments').calls;
    expect(sp).toContainEqual(['eq', 'tenant_id', T]);
    expect(sp).toContainEqual(['is', 'deleted_at', null]);
    expect(sp).toContainEqual(['gte', 'date', '2026-11-01']);
    expect(sp).toContainEqual(['lte', 'date', '2026-11-30']);
    const undated = log.find((l) => l.table === 'client_payments' && l.calls.some((c) => c[0] === 'or')).calls;
    expect(undated).toContainEqual(['gte', 'created_at', '2026-11-01']);
    expect(undated).toContainEqual(['lt', 'created_at', '2026-12-01']);
  });

  it('a failed read throws the real error (no short ledger)', async () => {
    const boom = { message: 'permission denied for table supplier_payments' };
    const { from } = fakeFrom((table) => (table === 'supplier_payments' ? { data: null, error: boom } : { data: [], error: null }));
    await expect(readGlPayments(from, T, { start: '2026-11-01', end: '2026-11-30' })).rejects.toBe(boom);
  });

  it('a read cut short by the ceiling throws rather than showing part of the money', async () => {
    const full = Array.from({ length: 1000 }, (_, i) => ({ id: `S${i}`, tenant_id: T, amount: 1 }));
    const { from } = fakeFrom((table) => (table === 'supplier_payments' ? { data: full, error: null } : { data: [], error: null }));
    await expect(readGlPayments(from, T, {})).rejects.toThrow(/more than this report can read/);
  }, 20000);

  it('nextDay rolls months and years', () => {
    expect(nextDay('2026-11-30')).toBe('2026-12-01');
    expect(nextDay('2026-12-31')).toBe('2027-01-01');
  });
});
