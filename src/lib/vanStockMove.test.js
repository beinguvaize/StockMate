import { describe, it, expect, vi, beforeEach } from 'vitest';
import { moveVanStock } from './vanStockMove';
import { createResendKeys } from './resendKeys';
import { transferOutcome } from './vehiclesView';

const base = { fromLocId: 'WH', toLocId: 'VAN', tenantId: 'T', userId: 'U', note: 'Van load to vehicle V1' };
const line = (productId, quantity) => ({ productId, quantity, name: productId });
const keysOf = () => { let n = 0; return createResendKeys(() => `id-${n += 1}`); };
const move = (rpc, items, keys = keysOf()) => moveVanStock(rpc, keys, { ...base, items });

beforeEach(() => sessionStorage.clear());   // unconfirmed moves are kept there

describe('moveVanStock', () => {
  it('uses transfer_inventory_atomic, one call per line, each with its own id', async () => {
    const rpc = vi.fn(async () => ({ data: true, error: null }));
    const out = await move(rpc, [line('A', 2), line('B', 0), line('C', 2)]);
    expect(out).toEqual({ transferred: 2, errors: [] });
    expect(rpc.mock.calls.map((c) => c[0])).toEqual(['transfer_inventory_atomic', 'transfer_inventory_atomic']);
    expect(rpc.mock.calls[0][1]).toMatchObject({ p_product_id: 'A', p_from_location_id: 'WH', p_to_location_id: 'VAN', p_qty: 2, p_op_id: 'id-1' });
    expect(rpc.mock.calls[1][1].p_op_id).toBe('id-2');
  });

  it('a real refusal is reported', async () => {
    const rpc = vi.fn(async () => ({ error: { code: 'P0001', message: 'TRANSFER_SHORT: only 1 in stock' } }));
    const out = await move(rpc, [line('A', 2)]);
    expect(out).toEqual({ transferred: 0, errors: ['Deduct error (A): TRANSFER_SHORT: only 1 in stock'] });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it('the answer was lost: the line is not confirmed, and sending it again moves the goods once', async () => {
    // A server that keeps the ids it has seen, and loses its first answer.
    const seen = new Set(); let van = 0; let lose = true;
    const rpc = async (_fn, p) => {
      const fresh = !seen.has(p.p_op_id);
      if (fresh) { seen.add(p.p_op_id); van += p.p_qty; }
      if (lose) { lose = false; return { data: null, error: { message: '', status: 504 } }; }
      return { data: fresh, error: null };
    };
    const keys = keysOf(); const items = [line('A', 5)];
    const first = await move(rpc, items, keys);
    expect(transferOutcome(items, { success: false, ...first }).unconfirmed).toHaveLength(1);
    const again = await move(rpc, items, keys);
    expect(van).toBe(5);
    expect(transferOutcome(items, { success: true, ...again }).lines).toMatchObject([{ status: 'moved', already: true }]);
    // confirmed: the same move made later is another move
    const later = await move(rpc, items, keys);
    expect(van).toBe(10);
    expect(later).toEqual({ transferred: 1, errors: [] });
  });

  it('never moves the goods in separate steps, whatever the server says', async () => {
    const rpc = vi.fn(async () => ({ error: { code: 'PGRST202', message: 'Could not find the function public.transfer_inventory_atomic' } }));
    const out = await move(rpc, [line('A', 3)]);
    expect(rpc.mock.calls.map((c) => c[0])).toEqual(['transfer_inventory_atomic']);
    expect(transferOutcome([line('A', 3)], { success: false, ...out }).failed).toHaveLength(1);
  });

  const BUSY = 'The server was busy, so this did not move. Try again. (SRV-02)';
  it('a busy server: plain words and the support code, and the line reads as not moved', async () => {
    for (const error of [{ code: '40P01', message: 'deadlock detected' }, { code: '57014', message: 'canceling statement due to statement timeout' }]) {
      const out = await move(async () => ({ error }), [line('A', 2)]);
      expect(out.errors).toEqual([`Deduct error (A): ${BUSY}`]);
      expect(transferOutcome([line('A', 2)], { success: false, ...out }).failed).toMatchObject([{ reason: BUSY }]);
    }
  });

  it('never says "did not move" when it may have: a connection that broke during the move', async () => {
    const broke = { code: 'PGRST001', message: 'Database client error. Retrying the connection.' };
    const out = await move(async () => ({ error: broke }), [line('A', 2)]);
    expect(out.errors).toEqual([`Deduct error (A): ${broke.message}`]);
    expect(transferOutcome([line('A', 2)], { success: false, ...out }).unconfirmed).toHaveLength(1);
  });
});

describe('a gateway page', () => {
  it('is never a line\'s reason', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const out = await move(async () => ({ error: { message: '<html><h1>502 Bad Gateway</h1></html>', status: 502 } }), [line('H', 1)]);
    expect(out.errors).toEqual(['Deduct error (H): The server did not answer.']);
    expect(out.unconfirmed).toEqual(['H']);
    vi.restoreAllMocks();
  });
});
