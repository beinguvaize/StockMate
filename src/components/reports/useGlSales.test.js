import { describe, it, expect, vi } from 'vitest';

vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: null }) }));

const { readGlSales, ID_CHUNK } = await import('./useGlSales');

const T = 'tenant-1';

/** A fake PostgREST builder: records calls, answers from `answer(table, calls)`. */
function fakeFrom(answer) {
  const log = [];
  const from = (table) => {
    const calls = [];
    const b = {};
    for (const m of ['select', 'eq', 'is', 'order', 'gte', 'lte', 'lt', 'in']) {
      b[m] = (...args) => { calls.push([m, ...args]); return b; };
    }
    b.limit = (n) => {
      calls.push(['limit', n]);
      log.push({ table, calls: [...calls] });
      return Promise.resolve(answer(table, calls));
    };
    b.range = (lo, hi) => {
      log.push({ table, calls: [...calls], lo, hi });
      return Promise.resolve(answer(table, calls, lo, hi));
    };
    return b;
  };
  return { from, log };
}

describe('readGlSales', () => {
  it('reads tax mode, sales with their lines, SALE ledger rows and returns for the window', async () => {
    const { from, log } = fakeFrom((table, calls) => {
      if (table === 'business_profile') return { data: [{ tax_mode: 'INCLUSIVE' }], error: null };
      if (table === 'sales') {
        return {
          data: [
            { id: 'S1', tenant_id: T, paidAmount: 100, sale_items: [] },
            { id: 'S2', tenant_id: T, paidAmount: 50, sale_items: [] },
            { id: 'S3', tenant_id: T, paidAmount: 0, sale_items: [] },
            { id: 'SX', tenant_id: 'other', paidAmount: 5 },
          ],
          error: null,
        };
      }
      if (table === 'account_transactions') {
        const byId = calls.find((c) => c[0] === 'in');
        if (byId) return { data: [{ id: 'A9', tenant_id: T, ref_id: 'S2' }], error: null };
        return { data: [{ id: 'A1', tenant_id: T, ref_id: 'S1', ref_type: 'SALE', amount: 100 }], error: null };
      }
      if (table === 'sales_returns') return { data: [{ id: 'R1', tenant_id: T, total_amount: 10 }], error: null };
      return { data: [], error: null };
    });
    const out = await readGlSales(from, T, { start: '2026-11-01', end: '2026-11-30' });
    expect(out.taxMode).toBe('INCLUSIVE');
    expect(out.sales.map((s) => s.id)).toEqual(['S1', 'S2', 'S3']);
    expect(out.receipts.map((a) => a.id)).toEqual(['A1']);
    expect(out.returns.map((r) => r.id)).toEqual(['R1']);
    // S1 found in the window; S2 found by id (a row on another date); S3 paid nothing, never asked
    expect([...out.ledgerSaleIds].sort()).toEqual(['S1', 'S2']);

    const sales = log.find((l) => l.table === 'sales').calls;
    expect(sales).toContainEqual(['eq', 'tenant_id', T]);
    expect(sales).toContainEqual(['is', 'deleted_at', null]);
    expect(sales).toContainEqual(['gte', 'date', '2026-11-01']);
    // sales.date is text with a time: the end is the next day, exclusive
    expect(sales).toContainEqual(['lt', 'date', '2026-12-01']);
    expect(sales[0][1]).toMatch(/sale_items\(line_total, tax_rate, deleted_at\)/);
    const rcpt = log.find((l) => l.table === 'account_transactions').calls;
    expect(rcpt).toContainEqual(['eq', 'ref_type', 'SALE']);
    const byId = log.find((l) => l.table === 'account_transactions' && l.calls.some((c) => c[0] === 'in')).calls;
    expect(byId).toContainEqual(['in', 'ref_id', ['S2']]);
    // each return carries its bill's void state (20270167)
    const rets = log.find((l) => l.table === 'sales_returns').calls;
    expect(rets[0][1]).toMatch(/sale_id/);
    expect(rets[0][1]).toMatch(/sale:sales\(voided_at, status, paymentStatus\)/);
  });

  it('asks for ledger rows by id in chunks', async () => {
    const many = Array.from({ length: ID_CHUNK + 5 }, (_, i) => ({ id: `S${i}`, tenant_id: T, paidAmount: 1 }));
    const { from, log } = fakeFrom((table) => {
      if (table === 'business_profile') return { data: [], error: null };
      if (table === 'sales') return { data: many, error: null };
      return { data: [], error: null };
    });
    const out = await readGlSales(from, T, {});
    expect(out.taxMode).toBeNull();
    const chunks = log.filter((l) => l.table === 'account_transactions' && l.calls.some((c) => c[0] === 'in'));
    expect(chunks.map((c) => c.calls.find((x) => x[0] === 'in')[2].length)).toEqual([ID_CHUNK, 5]);
  });

  it('a failed read throws the real error (no short ledger)', async () => {
    const boom = { message: 'permission denied for table sale_items' };
    const { from } = fakeFrom((table) => {
      if (table === 'business_profile') return { data: [], error: null };
      return table === 'sales' ? { data: null, error: boom } : { data: [], error: null };
    });
    await expect(readGlSales(from, T, { start: '2026-11-01', end: '2026-11-30' })).rejects.toBe(boom);
  });

  it('a failed tax-mode read throws too', async () => {
    const boom = { message: 'network' };
    const { from } = fakeFrom((table) => (table === 'business_profile' ? { data: null, error: boom } : { data: [], error: null }));
    await expect(readGlSales(from, T, {})).rejects.toBe(boom);
  });

  it('a read cut short by the ceiling throws rather than showing part of the sales', async () => {
    const full = Array.from({ length: 1000 }, (_, i) => ({ id: `S${i}`, tenant_id: T, paidAmount: 0 }));
    const { from } = fakeFrom((table) => {
      if (table === 'business_profile') return { data: [], error: null };
      return table === 'sales' ? { data: full, error: null } : { data: [], error: null };
    });
    await expect(readGlSales(from, T, {})).rejects.toThrow(/more than this report can read/);
  }, 20000);
});
