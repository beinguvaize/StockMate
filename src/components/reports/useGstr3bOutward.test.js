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
