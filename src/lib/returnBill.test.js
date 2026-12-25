import { describe, it, expect, vi, afterEach } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {}, restRpc: vi.fn() }));
const { readReturnBill } = await import('./clientRefundApi');

const played = (returns, error = null) => {
  const q = { select: () => q, eq: () => q, is: async () => ({ data: returns, error }) };
  return { from: () => q };
};
const read = (rpc, returns = [], error = null) => readReturnBill({ tenantId: 'T', saleId: 'S' }, played(returns, error), rpc);

describe('readReturnBill', () => {
  afterEach(() => vi.restoreAllMocks());
  it('the way, what was paid, and what is back already', async () => {
    const rpc = vi.fn(async () => ({ data: [{ way: 'INCLUSIVE', paid: '750' }] }));
    const k = await read(rpc, [
      { total_amount: '200', items: [{ id: 'A', quantity: 2 }] },
      { total_amount: 100.5, items: [{ id: 'A', quantity: '1' }, { id: 'B', quantity: 0.5 }] },
    ]);
    expect(rpc).toHaveBeenCalledWith('sale_gst_way', { p_sale_id: 'S', p_tenant_id: 'T' });
    expect(k).toEqual({ way: 'INCLUSIVE', paid: 750, back: new Map([['A', 3], ['B', 0.5]]), returned: 300.5 });
  });
  it('total not explained: paid is null, not 0', async () => {
    expect((await read(async () => ({ data: [{ way: 'NONE', paid: null }] }))).paid).toBeNull();
  });
  it('a server without the function: null, and nothing in the log', async () => {
    const log = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await read(async () => ({ data: null, error: { code: 'PGRST202' } }))).toBeNull();
    expect(log).not.toHaveBeenCalled();
  });
  it('any other failure: null, and logged', async () => {
    const log = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await read(async () => { throw new Error('no answer'); })).toBeNull();
    expect(await read(async () => ({ data: [{ way: 'NONE', paid: 1 }] }), null, new Error('no'))).toBeNull();
    expect(log).toHaveBeenCalledTimes(2);
  });
});
