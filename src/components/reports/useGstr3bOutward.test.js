import { describe, it, expect, vi } from 'vitest';

vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: null }) }));

const { readGstr3bOutward } = await import('./useGstr3bOutward');

describe('readGstr3bOutward', () => {
  it('asks get_gstr3b_outward for the shop and the period, and returns its answer', async () => {
    const calls = [];
    const answer = { section3_1: { a: { taxable: 100 } } };
    const rpc = (fn, args) => { calls.push([fn, args]); return Promise.resolve({ data: answer, error: null }); };
    await expect(readGstr3bOutward(rpc, 'T1', '2026-11-01', '2026-11-30')).resolves.toBe(answer);
    expect(calls).toEqual([['get_gstr3b_outward', { p_tenant_id: 'T1', p_from: '2026-11-01', p_to: '2026-11-30' }]]);
  });

  it('a failed read throws the server\'s own reason, never a zero answer', async () => {
    const rpc = () => Promise.resolve({ data: null, error: { message: 'Access denied' } });
    await expect(readGstr3bOutward(rpc, 'T1', '2026-11-01', '2026-11-30')).rejects.toThrow('Access denied');
  });

  it('an empty answer is a failure too', async () => {
    const rpc = () => Promise.resolve({ data: null, error: null });
    await expect(readGstr3bOutward(rpc, 'T1', '2026-11-01', '2026-11-30')).rejects.toThrow('GSTR-3B figures came back empty');
  });
});

const { readGstr3bInward, readGstr1Outward } = await import('./useGstr3bOutward');

describe('readGstr3bInward / readGstr1Outward', () => {
  it('ask their own function for the shop and the period', async () => {
    const calls = [];
    const rpc = (fn, args) => {
      calls.push([fn, args]);
      return Promise.resolve({ data: fn === 'get_gstr3b_inward' ? { itc: {} } : { bills: [], totals: {} }, error: null });
    };
    await readGstr3bInward(rpc, 'T1', '2026-11-01', '2026-11-30');
    await readGstr1Outward(rpc, 'T1', '2026-11-01', '2026-11-30');
    expect(calls.map((c) => c[0])).toEqual(['get_gstr3b_inward', 'get_gstr1_outward']);
    expect(calls[1][1]).toEqual({ p_tenant_id: 'T1', p_from: '2026-11-01', p_to: '2026-11-30' });
  });

  it('a failed or empty read throws, never zeros', async () => {
    const bad = () => Promise.resolve({ data: null, error: { message: 'Access denied' } });
    const empty = () => Promise.resolve({ data: {}, error: null });
    await expect(readGstr3bInward(bad, 'T1', 'a', 'b')).rejects.toThrow('Access denied');
    await expect(readGstr3bInward(empty, 'T1', 'a', 'b')).rejects.toThrow('GSTR-3B input tax came back empty');
    await expect(readGstr1Outward(empty, 'T1', 'a', 'b')).rejects.toThrow('GSTR-1 figures came back empty');
  });
});

const { readGstr3bSetoff } = await import('./useGstr3bOutward');

describe('readGstr3bSetoff', () => {
  it('asks get_gstr3b_setoff for the shop and the period', async () => {
    const calls = [];
    const rpc = (fn, args) => {
      calls.push([fn, args]);
      return Promise.resolve({ data: { liability: {}, cash: {}, cash_total: 0 }, error: null });
    };
    const d = await readGstr3bSetoff(rpc, 'T1', '2026-11-01', '2026-11-30');
    expect(calls).toEqual([['get_gstr3b_setoff', { p_tenant_id: 'T1', p_from: '2026-11-01', p_to: '2026-11-30' }]]);
    expect(d.cash_total).toBe(0);
  });

  it('a failed or empty read throws the reason, never a local sum', async () => {
    const bad = () => Promise.resolve({ data: null, error: { message: 'GSTR3B_PERIOD_INVALID' } });
    const empty = () => Promise.resolve({ data: { liability: {}, cash: {} }, error: null });
    await expect(readGstr3bSetoff(bad, 'T1', 'a', 'b')).rejects.toThrow('GSTR3B_PERIOD_INVALID');
    await expect(readGstr3bSetoff(empty, 'T1', 'a', 'b')).rejects.toThrow('GSTR-3B tax to pay came back empty');
  });
});
