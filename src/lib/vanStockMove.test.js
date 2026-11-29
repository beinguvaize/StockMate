import { describe, it, expect, vi } from 'vitest';
import { moveVanStock, isMissingRpcFunction } from './vanStockMove';

const reasons = { out: 'Van load to vehicle V1', in: 'Van load from warehouse', rollback: 'Rollback failed van load' };
const base = { fromLocId: 'WH', toLocId: 'VAN', tenantId: 'T', userId: 'U', note: 'Van load to vehicle V1', reasons };
const MISSING = { code: 'PGRST202', message: 'Could not find the function public.transfer_inventory_atomic' };

describe('moveVanStock', () => {
  it('uses transfer_inventory_atomic, one call per line', async () => {
    const rpc = vi.fn(async () => ({ error: null }));
    const out = await moveVanStock(rpc, { ...base, items: [{ productId: 'A', quantity: 2 }, { productId: 'B', quantity: 0 }] });
    expect(out).toEqual({ transferred: 1, errors: [] });
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(rpc.mock.calls[0][0]).toBe('transfer_inventory_atomic');
    expect(rpc.mock.calls[0][1]).toMatchObject({ p_product_id: 'A', p_from_location_id: 'WH', p_to_location_id: 'VAN', p_qty: 2 });
  });

  it('a real refusal is reported, not retried the old way', async () => {
    const rpc = vi.fn(async () => ({ error: { code: 'P0001', message: 'TRANSFER_SHORT: only 1 in stock' } }));
    const out = await moveVanStock(rpc, { ...base, items: [{ productId: 'A', quantity: 2 }] });
    expect(out.transferred).toBe(0);
    expect(out.errors).toEqual(['Deduct error (A): TRANSFER_SHORT: only 1 in stock']);
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it('falls back to the old adjust_inventory_atomic pair when the function is absent', async () => {
    const rpc = vi.fn(async (name) => ({ error: name === 'transfer_inventory_atomic' ? MISSING : null }));
    const out = await moveVanStock(rpc, { ...base, items: [{ productId: 'A', quantity: 3 }, { productId: 'B', quantity: 1 }] });
    expect(out).toEqual({ transferred: 2, errors: [] });
    const names = rpc.mock.calls.map((c) => c[0]);
    // probed once, then the old path for every line
    expect(names).toEqual(['transfer_inventory_atomic', 'adjust_inventory_atomic', 'adjust_inventory_atomic',
      'adjust_inventory_atomic', 'adjust_inventory_atomic']);
    expect(rpc.mock.calls[1][1]).toMatchObject({ p_product_id: 'A', p_location_id: 'WH', p_amount: -3, p_reason: reasons.out });
    expect(rpc.mock.calls[2][1]).toMatchObject({ p_product_id: 'A', p_location_id: 'VAN', p_amount: 3, p_reason: reasons.in });
  });

  it('fallback puts stock back when the add fails', async () => {
    let n = 0;
    const rpc = vi.fn(async (name) => {
      if (name === 'transfer_inventory_atomic') return { error: MISSING };
      n += 1;
      return { error: n === 2 ? { message: 'boom' } : null };
    });
    const out = await moveVanStock(rpc, { ...base, items: [{ productId: 'A', quantity: 3 }] });
    expect(out.errors).toEqual(['Add error (A): boom']);
    expect(rpc.mock.calls[3][1]).toMatchObject({ p_location_id: 'WH', p_amount: 3, p_reason: reasons.rollback });
  });

  it('isMissingRpcFunction', () => {
    expect(isMissingRpcFunction(MISSING)).toBe(true);
    expect(isMissingRpcFunction({ code: '42883', message: 'x' })).toBe(true);
    expect(isMissingRpcFunction({ code: 'P0001', message: 'no' })).toBe(false);
    expect(isMissingRpcFunction(null)).toBe(false);
  });
});
